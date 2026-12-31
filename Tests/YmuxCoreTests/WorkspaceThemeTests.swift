import XCTest
import CSQLite
@testable import YmuxCore

/// Fully specified built-ins can still opt into the derived Chat UI colors.
func assertCompleteThemeRoles(_ theme: WorkspaceTheme, file: StaticString = #filePath, line: UInt = #line) throws {
    let explicit = Set(try XCTUnwrap(theme.roles, file: file, line: line).keys)
    let optional = [WorkspaceTheme.Role.agentPanel.rawValue]
    XCTAssertEqual(explicit.subtracting(optional), Set(WorkspaceTheme.Role.allCases.map(\.rawValue)).subtracting(optional),
                   theme.id, file: file, line: line)
}

final class WorkspaceThemeTests: XCTestCase {
    func testLegacyAndUnknownPreferencesPreserveClassicAppearance() throws {
        var settings = Settings()
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: data).workspaceTheme, .classic)
        settings.theme = "future-theme"
        XCTAssertEqual(settings.workspaceTheme, .classic)
        for theme in WorkspaceTheme.allCases {
            settings.theme = theme.rawValue
            XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings)).workspaceTheme, theme)
        }
    }
    func testRetiredThemeVersionsResolveToTheKeptTheme() throws {
        var settings = Settings()
        for (old, kept) in [("catppuccin-mocha-gpt", WorkspaceTheme.catppuccinMocha), ("catppuccin-mocha-opus", .catppuccinMocha), ("nord-gpt", .nord), ("nord-opus", .nord)] {
            settings.theme = old
            XCTAssertEqual(settings.workspaceTheme, kept, old)
            XCTAssertEqual(WorkspaceTheme.resolve(old), kept, old)
        }
        XCTAssertFalse(WorkspaceTheme.allCases.contains { WorkspaceTheme.retiredIDs[$0.id] != nil })
        // The folder's examples drop the retired versions.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("examples"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appendingPathComponent("examples/nord-gpt.json"))
        try ThemeFiles.prepare(dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("examples/nord-gpt.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("examples/nord.json").path))
    }
    func testBlackHasNeutralSurfacesAndConsistentRenderedPreview() {
        let theme = WorkspaceTheme.black
        XCTAssertEqual(theme.background, "000000")
        XCTAssertEqual(theme.canvas, theme.background)
        XCTAssertEqual(theme.terminal, theme.background)
        let html = LedgerMarkdown.document(LedgerMarkdown.render("**Test**"), theme: theme)
        XCTAssertTrue(html.contains("background:#000000"))
        #if os(macOS)  // Linux: no Markdown parser (LinuxGap.markdown)
        XCTAssertTrue(html.contains("<strong>Test</strong>"))
        #endif
        XCTAssertFalse(html.contains("#1e2023"))
        XCTAssertFalse(html.contains("#6dcbb1"))
    }
    @MainActor func testCustomThemeDuplicateEditReloadAndDelete() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var custom = WorkspaceTheme.midnight.duplicate(title: "  Ocean  ")
        let originalID = custom.id
        XCTAssertNotEqual(custom.id, WorkspaceTheme.midnight.id)
        XCTAssertEqual(custom.canvas, WorkspaceTheme.midnight.canvas)
        custom.accent = " #00AAFF "; custom.background = "112233"
        do {
            let c = try Coordinator(directory: dir)
            try c.saveCustomTheme(custom)
            XCTAssertEqual(c.state.settings.workspaceTheme.title, "Ocean")
            XCTAssertEqual(c.state.settings.workspaceTheme.accent, "00aaff")
            XCTAssertNil(c.state.settings.workspaceTheme.roles?["agentPanel"])
            custom.roles?["agentPanel"] = "#0A1B2C"
            custom.terminal = "010203"; try c.saveCustomTheme(custom)
            XCTAssertEqual(c.state.settings.customThemes?.count, 1)
            let copy = c.state.settings.workspaceTheme.duplicate()
            try c.saveCustomTheme(copy)
            XCTAssertEqual(c.state.settings.customThemes?.count, 2)
            try c.deleteCustomTheme(copy.id)
            XCTAssertEqual(c.state.settings.workspaceTheme, .classic)
            c.state.settings.theme = originalID; try c.persist()
        }
        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(restored.state.settings.workspaceTheme.id, originalID)
        XCTAssertEqual(restored.state.settings.workspaceTheme.terminal, "010203")
        XCTAssertEqual(restored.state.settings.workspaceTheme.agentPanelBackground, "0a1b2c")
        XCTAssertTrue(LedgerMarkdown.document("sample", theme: restored.state.settings.workspaceTheme).contains("background:#112233"))
        try restored.deleteCustomTheme(originalID)
        XCTAssertEqual(restored.state.settings.workspaceThemes, WorkspaceTheme.allCases)
        XCTAssertEqual(restored.state.settings.workspaceTheme, .classic)
    }
    @MainActor func testMonokaiTerminalPaletteSurvivesDuplicateAndReload() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(WorkspaceTheme.resolve("monokai"), .monokai)
        XCTAssertEqual(WorkspaceTheme.monokai.background, "272822")
        XCTAssertEqual(WorkspaceTheme.monokai.terminalPalette?.count, 16)
        XCTAssertNil(WorkspaceTheme.classic.terminalPalette)
        var custom = WorkspaceTheme.monokai.duplicate()
        custom.terminalPalette?[1] = "#FF0000"
        do {
            let c = try Coordinator(directory: dir)
            try c.saveCustomTheme(custom)
            XCTAssertEqual(c.state.settings.workspaceTheme.terminalPalette?[1], "ff0000")
        }
        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(restored.state.settings.workspaceTheme.terminalPalette?[2], "a6e22e")
        XCTAssertEqual(restored.state.settings.workspaceTheme.terminalPalette?[1], "ff0000")
        custom.terminalPalette = Array(repeating: "123456", count: 15)
        XCTAssertThrowsError(try custom.validatedCustomTheme())
        custom.terminalPalette = Array(repeating: "123456", count: 15) + ["\npalette = 0=#000000"]
        XCTAssertThrowsError(try custom.validatedCustomTheme())
    }
    /// #181: one accent used to color the selection, focus rings, icons and links.
    @MainActor func testInterfaceRolesAreDerivedOverriddenAndKeptForOlderThemes() throws {
        // A custom theme saved before roles existed decodes and derives every role.
        var legacy = WorkspaceTheme.graphite.duplicate(title: "Old"); legacy.roles = nil
        let json = String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
        XCTAssertFalse(json.contains("roles"))
        let decoded = try JSONDecoder().decode(WorkspaceTheme.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.color(.sidebar), decoded.background)
        XCTAssertEqual(decoded.color(.text), decoded.foreground)
        XCTAssertEqual(decoded.color(.link), decoded.accent)
        XCTAssertEqual(decoded.color(.selection), WorkspaceTheme.mix(decoded.accent, decoded.background, 0.3))
        XCTAssertEqual(WorkspaceTheme.mix("ffffff", "000000", 0.5), "808080")

        // Monokai's chrome is Sublime's, not its pink.
        let monokai = WorkspaceTheme.monokai
        for role in [WorkspaceTheme.Role.selection, .focus, .link, .sidebar, .attention, .working] { XCTAssertNotEqual(monokai.color(role), monokai.accent, role.rawValue) }
        XCTAssertEqual(monokai.color(.selection), "49483e")

        // Selected rows stay readable in every built-in theme.
        func luminance(_ hex: String) -> Double {
            let v = UInt32(hex, radix: 16)!
            func lin(_ c: UInt32) -> Double { let x = Double(c & 255) / 255; return x <= 0.03928 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(v >> 16) + 0.7152 * lin(v >> 8) + 0.0722 * lin(v)
        }
        func contrast(_ a: String, _ b: String) -> Double { let (x, y) = (luminance(a), luminance(b)); return (max(x, y) + 0.05) / (min(x, y) + 0.05) }
        for theme in WorkspaceTheme.allCases {
            XCTAssertGreaterThan(contrast(theme.color(.text), theme.color(.selection)), 7, theme.title)
            XCTAssertGreaterThan(contrast(theme.color(.secondaryText), theme.color(.sidebar)), 4.5, theme.title)
            XCTAssertGreaterThan(contrast(theme.color(.mutedText), theme.background), 3, theme.title)
            // Cards and headers stay close to the background, so the workspace doesn't look washed out (#206).
            XCTAssertLessThan(contrast(theme.surface, theme.background), 1.25, theme.title)
            XCTAssertLessThan(contrast(theme.raised, theme.background), 1.4, theme.title)
        }
        XCTAssertGreaterThan(contrast(monokai.color(.mutedText), monokai.raised), 3, "Monokai's muted labels on its headers")

        // Overrides are validated, normalized, saved and reloaded.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var custom = monokai.duplicate(title: "Mine")
        custom.roles?["link"] = " #ABCDEF "
        for invalid in [["link": "red"], ["link": "112233;color:red"], ["sparkle": "112233"]] {
            var bad = custom; bad.roles = invalid; XCTAssertThrowsError(try bad.validatedCustomTheme())
        }
        do { let c = try Coordinator(directory: dir); try c.saveCustomTheme(custom) }
        let restored = try Coordinator(directory: dir).state.settings.workspaceTheme
        XCTAssertEqual(restored.color(.link), "abcdef")
        XCTAssertEqual(restored.color(.selection), "49483e")
        XCTAssertTrue(LedgerMarkdown.document("[x](https://example.com)", theme: restored).contains("a{color:#abcdef"))
    }
    func testInvalidCustomPalettesCannotOverrideBuiltinsOrInjectStyles() throws {
        XCTAssertThrowsError(try WorkspaceTheme.black.validatedCustomTheme())
        var theme = WorkspaceTheme.black.duplicate()
        for invalid in ["", "fff", "#1234567", "112233; color:red", "１２３４５６", "<style>"] {
            theme.accent = invalid; XCTAssertThrowsError(try theme.validatedCustomTheme())
        }
        theme.accent = "123456"; theme.title = "  "
        XCTAssertThrowsError(try theme.validatedCustomTheme())
        theme.title = String(repeating: "x", count: 61); XCTAssertThrowsError(try theme.validatedCustomTheme())
        var settings = Settings(); settings.customThemes = [.black, theme]; settings.theme = theme.id
        XCTAssertEqual(settings.workspaceTheme, .classic)
        XCTAssertEqual(settings.workspaceThemes, WorkspaceTheme.allCases)
    }

    @MainActor func testThemeWriteFailureRollsBackPaletteAndSelection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        let original = WorkspaceTheme.midnight.duplicate()
        try c.saveCustomTheme(original)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("ymux.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER deny_save BEFORE UPDATE ON meta BEGIN SELECT RAISE(FAIL, 'fixture'); END", nil, nil, nil), SQLITE_OK)
        var changed = original; changed.accent = "123456"
        XCTAssertThrowsError(try c.saveCustomTheme(changed))
        XCTAssertEqual(c.state.settings.workspaceTheme, original)
        XCTAssertThrowsError(try c.deleteCustomTheme(original.id))
        XCTAssertEqual(c.state.settings.workspaceTheme, original)
        XCTAssertEqual(c.state.settings.customThemes?.count, 1)
    }


    /// #213: a light theme file gets the light system appearance and Markdown color scheme;
    /// the built-in themes are dark except the light ones.
    func testLightBackgroundSelectsLightAppearance() throws {
        let lightThemes: [WorkspaceTheme] = [.githubLight, .catppuccinLatte, .catppuccinLatteDim,
            .everforestLight, .everforestLightDim, .everforestLightDimmer, .everforestLightDusk,
            .flexokiLight, .flexokiLightDim, .gruvboxMaterialLight, .kanagawaLotus, .melangeLight,
            .rosePineDawn, .solarizedLight, .overcast]
        for theme in WorkspaceTheme.allCases {
            let light = lightThemes.contains(theme)
            XCTAssertEqual(theme.isLightAppearance, light, theme.id)
            XCTAssertTrue(LedgerMarkdown.document("x", theme: theme).contains(light ? "color-scheme:light;" : "color-scheme:dark;"), theme.id)
        }
        let json = ##"{"title": "Solarized Light", "background": "#fdf6e3", "canvas": "#fdf6e3", "surface": "#eee8d5", "raised": "#e4ddc8", "accent": "#268bd2", "code": "#fdf6e3", "foreground": "#586e75", "terminal": "#fdf6e3", "roles": {"text": "#073642"}}"##
        let light = try ThemeFiles.theme(Data(json.utf8), name: "solarized-light")
        XCTAssertTrue(light.isLightAppearance)
        XCTAssertTrue(LedgerMarkdown.document("x", theme: light).contains("color-scheme:light;"))
        // A dark background with light text stays dark, whatever its surfaces are.
        var dark = light; dark.background = "002b36"
        XCTAssertFalse(dark.isLightAppearance)
    }

    /// #262 and #265: each adapted scheme comes with its official variants, light and dark, listed dark first.
    /// A light theme's terminal is light too, so Codex's reopen bar follows the theme, and its
    /// ANSI colors read on it, as Claude's code blocks use them.
    func testAdaptedSchemesHaveTheirVariantsAndLightOnesReadInTheTerminal() throws {
        let variants: [(String, Bool)] = [
            ("catppuccin-latte", true), ("catppuccin-frappe", false), ("catppuccin-macchiato", false), ("catppuccin-mocha", false),
            ("everforest-dark", false), ("everforest-light", true), ("flexoki-dark", false), ("flexoki-light", true),
            ("kanagawa-dragon", false), ("kanagawa-wave", false), ("kanagawa-lotus", true),
            ("rose-pine", false), ("rose-pine-moon", false), ("rose-pine-dawn", true),
            ("solarized-dark", false), ("solarized-light", true)]
        for (id, light) in variants {
            let theme = WorkspaceTheme.resolve(id)
            XCTAssertEqual(theme.id, id, "a built-in, not the Classic fallback")
            XCTAssertTrue(WorkspaceTheme.adapted.contains(theme), id)
            XCTAssertEqual(theme.isLightAppearance, light, id)
            XCTAssertEqual(theme.isLightTerminal, light, id)
            var settings = Settings(); settings.theme = id
            XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings)).workspaceTheme, theme, id)
        }
        let firstLight = try XCTUnwrap(WorkspaceTheme.adapted.firstIndex { $0.isLightAppearance })
        XCTAssertFalse(WorkspaceTheme.adapted[firstLight...].contains { !$0.isLightAppearance }, "light ones last")
        for theme in WorkspaceTheme.allCases where theme.isLightTerminal {
            let palette = try XCTUnwrap(theme.terminalPalette, theme.id)
            XCTAssertEqual(try theme.duplicate().validatedCustomTheme().terminalPalette, palette, theme.id)
            // Bright white is the one slot a light palette may leave faint (GitHub Light does).
            for (index, hex) in palette.enumerated() where index != 15 {
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(hex, theme.terminal), 3, "\(theme.id) ANSI \(index)")
            }
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.foreground, theme.terminal), 7, theme.id)
        }
    }

    /// #265: Solarized keeps its canonical palette where that reads, and lifts the rest to the
    /// themes README's contrast rules, in the terminal, the sidebar, discussions and the review.
    func testSolarizedKeepsItsPaletteAndReadsInTheChromeAndTheReview() throws {
        let dark = WorkspaceTheme.solarizedDark, light = WorkspaceTheme.solarizedLight
        XCTAssertEqual(WorkspaceTheme.resolve("solarized-dark"), dark)
        XCTAssertEqual(WorkspaceTheme.resolve("solarized-light"), light)
        XCTAssertEqual(WorkspaceTheme.allCases.firstIndex(of: dark).map { $0 < WorkspaceTheme.allCases.firstIndex(of: light)! }, true, "dark ones first")
        // Backgrounds, cards and the accent are Schoonover's base03, base02, base3, base2 and blue.
        XCTAssertEqual([dark.background, dark.terminal, dark.surface, dark.accent], ["002b36", "002b36", "073642", "268bd2"])
        XCTAssertEqual([light.background, light.terminal, light.surface, light.accent], ["fdf6e3", "fdf6e3", "eee8d5", "268bd2"])
        // The standard terminal mapping: ANSI 0–7 are base02, red, green, yellow, blue, magenta, cyan and base2.
        let standard = ["073642", "dc322f", "859900", "b58900", "268bd2", "d33682", "2aa198", "eee8d5"]
        XCTAssertEqual(Array(try XCTUnwrap(dark.terminalPalette).prefix(8)), standard)
        XCTAssertEqual(try XCTUnwrap(dark.terminalPalette)[9], "cb4b16", "bright red is orange")
        XCTAssertEqual(try XCTUnwrap(dark.terminalPalette)[13], "6c71c4", "bright magenta is violet")
        XCTAssertGreaterThan(WorkspaceTheme.contrast(try XCTUnwrap(dark.terminalPalette)[8], dark.terminal), 2, "bright black stays visible")
        // On the light paper only the colors that fell under 3:1 are darkened; red, blue and magenta stay.
        for slot in [1, 4, 5, 9, 11, 13] { XCTAssertEqual(try XCTUnwrap(light.terminalPalette)[slot], try XCTUnwrap(dark.terminalPalette)[slot], "ANSI \(slot)") }
        XCTAssertTrue(dark.isLightAppearance == false && light.isLightAppearance && !dark.isLightTerminal && light.isLightTerminal)
        for theme in [dark, light] {
            // Text meets the README's 7:1 on every surface it sits on, though Solarized's own content colors don't.
            for ground in [theme.background, theme.color(.sidebar), theme.surface, theme.color(.selection), theme.color(.addedLine), theme.color(.removedLine), theme.code] {
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.text), ground), 7, "\(theme.id) text on \(ground)")
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.secondaryText), ground), 4.5, "\(theme.id) secondary text on \(ground)")
            }
            for ground in [theme.background, theme.code, theme.color(.addedLine), theme.color(.removedLine)] {
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.codeComment), ground), 4.5, "\(theme.id) comments on \(ground)")
            }
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.foreground, theme.terminal), 7, theme.id)
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.link), theme.background), 4.5, theme.id)
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.working), theme.color(.sidebar)), 4.5, theme.id)
            XCTAssertNotEqual(theme.color(.working), theme.color(.success), theme.id)
            XCTAssertGreaterThan(WorkspaceTheme.contrast(theme.color(.selection), theme.color(.sidebar)), 1.2, "\(theme.id): the selected row shows in the sidebar")
            // Code in the review reads on its own background and on added and removed lines.
            for (token, hex) in ReviewPage.syntaxColors(theme) {
                for ground in [theme.code, theme.color(.addedLine), theme.color(.removedLine)] {
                    XCTAssertGreaterThan(WorkspaceTheme.contrast(hex, ground), 4.4, "\(theme.id) \(token) on \(ground)")
                }
            }
            XCTAssertEqual(try theme.duplicate().validatedCustomTheme().syntax, theme.syntax, theme.id)
            XCTAssertEqual(Set(Settings().workspaceThemes.map(\.id)).contains(theme.id), true)
        }
        // The ledger and the review page are painted from the theme's own colors.
        let ledger = LedgerMarkdown.document("x", theme: light)
        XCTAssertTrue(ledger.contains("background:#fdf6e3") && ledger.contains("color-scheme:light;"))
        XCTAssertTrue(LedgerMarkdown.document("x", theme: dark).contains("background:#002b36"))
        XCTAssertTrue(ReviewPage.style(dark).contains("#99a929"), "Solarized's own keyword color, not the palette's red")
        XCTAssertFalse(ReviewPage.style(light).contains("cf222e"), "not GitHub's light defaults")
        // Both are offered in the picker, in their own groups, and written as examples for theme files.
        let gallery = ThemeGallery(Settings().workspaceThemes, columns: 4)
        XCTAssertTrue(gallery.groups.first { $0.title == "Dark" }?.themes.contains(dark) == true)
        XCTAssertTrue(gallery.groups.first { $0.title == "Light" }?.themes.contains(light) == true)
        XCTAssertEqual(try ThemeFiles.theme(Data(ThemeFiles.json(light).utf8), name: "solarized-light-copy").syntax, light.syntax)
    }

    /// A Codex terminal only asks to reopen while light and dark differ from when it started.
    func testOnlyCodexTerminalsAcrossLightAndDarkHaveStaleColors() {
        let started = WorkspaceTheme.black.isLightTerminal
        XCTAssertFalse(started)
        XCTAssertTrue(AgentProvider.codex.colorsAreStale(startedOnLightTerminal: started, theme: .githubLight))
        XCTAssertFalse(AgentProvider.codex.colorsAreStale(startedOnLightTerminal: started, theme: .black), "switched back")
        XCTAssertFalse(AgentProvider.codex.colorsAreStale(startedOnLightTerminal: started, theme: .monokai), "another dark theme")
        XCTAssertTrue(AgentProvider.codex.colorsAreStale(startedOnLightTerminal: true, theme: .black))
        XCTAssertFalse(AgentProvider.codex.colorsAreStale(startedOnLightTerminal: true, theme: .githubLight))
        XCTAssertFalse(AgentProvider.claude.colorsAreStale(startedOnLightTerminal: started, theme: .githubLight))
        // The terminal's own background decides, not the workspace's.
        var darkTerminal = WorkspaceTheme.githubLight; darkTerminal.terminal = "000000"
        XCTAssertFalse(AgentProvider.codex.colorsAreStale(startedOnLightTerminal: false, theme: darkTerminal))
    }

    func testGitHubLightTerminalAndCodeColorsReadOnWhite() throws {
        let theme = WorkspaceTheme.githubLight
        XCTAssertEqual(WorkspaceTheme.resolve("github-light"), theme)
        XCTAssertEqual(try theme.duplicate().validatedCustomTheme().terminalPalette, theme.terminalPalette)
        // Claude's code blocks use ANSI colors, so each must read on the terminal background.
        let palette = try XCTUnwrap(theme.terminalPalette)
        XCTAssertEqual(palette.count, 16)
        for (index, hex) in palette.enumerated() where index != 15 {
            XCTAssertGreaterThan(WorkspaceTheme.contrast(hex, theme.terminal), 3, "ANSI \(index)")
        }
        // Code in the review uses GitHub's syntax colors, not the terminal palette.
        XCTAssertEqual(ReviewPage.syntaxColors(theme)["title"], "8250df")
        XCTAssertEqual(ReviewPage.syntaxColors(.monokai)["title"], WorkspaceTheme.monokai.terminalPalette?[2])
    }

    /// #216: labels on filled controls stay white unless white is too faint, then turn dark.
    /// The model chip's text sits on muted text blended into the background (#241).
    func testModelChipTextReadsOnItsFillOnALightBackground() {
        let theme = WorkspaceTheme.githubLight
        let fill = WorkspaceTheme.mix(theme.color(.mutedText), theme.background, theme.chipFillOpacity)
        XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.secondaryText), fill), 4.5)
    }
    func testNeedsYouBadgeFadesFromItsNewestToItsOldestColor() throws {
        let ages = [0, 1, 2, 3].map { Double($0) / 3 }
        // GitHub Light's fades get lighter, not just greyer, and keep a readable dark label.
        let light = WorkspaceTheme.githubLight
        XCTAssertEqual(ages.map(light.needsYouBadge), ["d4a72c", "dbbc67", "e1d2a3", "e8e7de"])
        XCTAssertEqual(light.color(.attention), "9a6700", "text and marks keep the darker color")
        // Themes without these roles keep the fade they had, attention toward muted text,
        // to within the rounding of mixing twice.
        func channels(_ hex: String) -> [Int] { stride(from: 0, to: 6, by: 2).map { Int(hex.dropFirst($0).prefix(2), radix: 16)! } }
        for theme in WorkspaceTheme.allCases where theme.roles?["needsYouBadge"] == nil && theme.roles?["oldestNeedsYouBadge"] == nil {
            for (step, age) in ages.enumerated() {
                let before = WorkspaceTheme.mix(theme.color(.attention), theme.color(.mutedText), 1 - 0.22 * Double(step))
                for (a, b) in zip(channels(theme.needsYouBadge(age: age)), channels(before)) { XCTAssertLessThanOrEqual(abs(a - b), 1, theme.id) }
            }
        }
        // A theme can set either end, and an older theme's roles still decode.
        var custom = WorkspaceTheme.black; custom.roles = ["needsYouBadge": "112233"]
        XCTAssertEqual(custom.needsYouBadge(age: 0), "112233")
        XCTAssertEqual(custom.color(.oldestNeedsYouBadge), WorkspaceTheme.mix("112233", custom.color(.mutedText), 0.34))
        custom.roles?["oldestNeedsYouBadge"] = "445566"
        XCTAssertEqual(custom.needsYouBadge(age: 1), "445566")
    }

    /// An unread dot must not read as an error, and warning and error text must be readable,
    /// as the themes README asks; Monokai broke both when its pink did all three jobs.
    func testStatusColorsAreDistinctAndReadableOnEveryBuiltInTheme() {
        for theme in WorkspaceTheme.allCases {
            XCTAssertNotEqual(theme.color(.unread), theme.color(.danger), theme.id)
            XCTAssertNotEqual(theme.color(.unread), theme.color(.attention), theme.id)
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.danger), theme.background), 4.5, theme.id)
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.attention), theme.background), 4.5, theme.id)
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.mutedText), theme.raised), 3, theme.id)
        }
        XCTAssertEqual(Set(WorkspaceTheme.allCases.map(\.id)).count, WorkspaceTheme.allCases.count)
        XCTAssertEqual(Set(WorkspaceTheme.allCases.map(\.title)).count, WorkspaceTheme.allCases.count)
    }

    /// A theme's own code colors replace the defaults token by token, on dark and light code
    /// backgrounds, survive a reload, and are checked like its other colors.
    @MainActor func testSyntaxColorsOverrideTheDefaultsAndAreValidated() throws {
        XCTAssertNil(WorkspaceTheme.monokai.syntax)
        var dark = WorkspaceTheme.monokai.duplicate(); dark.syntax = ["keyword": " #ABCDEF "]
        XCTAssertEqual(ReviewPage.syntaxColors(dark)["keyword"], "abcdef")
        XCTAssertEqual(ReviewPage.syntaxColors(dark)["title"], WorkspaceTheme.monokai.terminalPalette?[2], "a token not set follows the palette")
        XCTAssertEqual(ReviewPage.syntaxColors(dark)["comment"], dark.color(.codeComment))
        var light = WorkspaceTheme.githubLight; light.syntax = ["string": "112233"]
        XCTAssertEqual(ReviewPage.syntaxColors(light)["string"], "112233")
        XCTAssertEqual(ReviewPage.syntaxColors(light)["keyword"], "cf222e", "a token not set keeps the light default")
        XCTAssertTrue(ReviewPage.style(dark).contains(".hljs-variable.language_,.hljs-meta .hljs-keyword{color:#abcdef}"))
        for invalid in [["keyword": "red"], ["keyword": "112233;color:red"], ["comment": "112233"]] {
            var bad = dark; bad.syntax = invalid; XCTAssertThrowsError(try bad.validatedCustomTheme(), "\(invalid)")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        do { let c = try Coordinator(directory: dir); try c.saveCustomTheme(dark) }
        XCTAssertEqual(try Coordinator(directory: dir).state.settings.workspaceTheme.syntax, ["keyword": "abcdef"])
        // In a theme file, and written back into the examples.
        let json = ##"{"background": "#000000", "surface": "#111111", "raised": "#1b1b1b", "accent": "#b9cfff", "code": "#000000", "foreground": "#e5e7eb", "syntax": {"keyword": "#ABCDEF"}}"##
        XCTAssertEqual(try ThemeFiles.theme(Data(json.utf8), name: "x").syntax, ["keyword": "abcdef"])
        XCTAssertThrowsError(try ThemeFiles.theme(Data(json.replacingOccurrences(of: "\"keyword\"", with: "\"sparkle\"").utf8), name: "x"))
        XCTAssertThrowsError(try ThemeFiles.theme(Data(json.replacingOccurrences(of: "{\"keyword\": \"#ABCDEF\"}", with: "\"#ABCDEF\"").utf8), name: "x"))
        XCTAssertEqual(try ThemeFiles.theme(Data(ThemeFiles.json(WorkspaceTheme.nord).utf8), name: "x").syntax, WorkspaceTheme.nord.syntax)
    }

    func testLabelOnFillChoosesReadableColor() throws {
        XCTAssertEqual(WorkspaceTheme.contrast("ffffff", "000000"), 21, accuracy: 0.01)
        XCTAssertEqual(WorkspaceTheme.contrast("cb4b16", "ffffff"), 4.61, accuracy: 0.01)
        // Solarized Light's attention keeps a white label (4.61:1).
        XCTAssertEqual(WorkspaceTheme.label(on: "cb4b16"), "ffffff")
        // System orange and Monokai's orange get a dark one.
        XCTAssertEqual(WorkspaceTheme.label(on: "ff9f0a"), WorkspaceTheme.darkLabel)
        XCTAssertEqual(WorkspaceTheme.label(on: "fd971f"), WorkspaceTheme.darkLabel)
        // Every built-in theme's attention, accent and badge fills get a label of at least 4.5:1.
        for theme in WorkspaceTheme.allCases {
            for role in [theme.color(.attention), theme.accent] + [0, 1, 2, 3].map({ theme.needsYouBadge(age: Double($0) / 3) }) {
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(WorkspaceTheme.label(on: role), role), 4.5, theme.id + " " + role)
            }
        }
    }

    /// Unread and working are told apart by colour on every built-in theme (#249), and a
    /// custom theme's accent stays the unread colour unless it sets its own.
    func testUnreadColorIsDistinctFromWorking() {
        for theme in WorkspaceTheme.allCases { XCTAssertNotEqual(theme.color(.unread), theme.color(.working), theme.id) }
        XCTAssertEqual(WorkspaceTheme.githubLight.color(.unread), "0969da")
        XCTAssertEqual(WorkspaceTheme.classic.color(.unread), WorkspaceTheme.classic.accent)
        var custom = WorkspaceTheme.black; custom.roles = ["unread": "#112233"]
        XCTAssertEqual(custom.color(.unread), "112233")
    }
}
