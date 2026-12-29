import XCTest
@testable import YmuxCore

final class VAWorkspaceThemeTests: XCTestCase {
    private let variants: [(source: String, variant: String)] = [
        ("catppuccin-mocha", "catppuccin-mocha-black"), ("everforest-dark", "everforest-black"),
        ("kanagawa-dragon", "kanagawa-dragon-black"), ("nord", "nord-black"),
        ("rose-pine", "rose-pine-black"), ("switchboard", "lantern"),
    ]

    func testBlackThemesFollowTheirFamiliesAndRoundTripAsFiles() throws {
        let gallery = ThemeGallery(WorkspaceTheme.allCases, columns: 4)
        let dark = try XCTUnwrap(gallery.groups.first { $0.title == "Dark" }).themes.map(\.id)
        for (source, id) in variants {
            let index = try XCTUnwrap(dark.firstIndex(of: source))
            XCTAssertEqual(dark.dropFirst(index + 1).first, id)
            let theme = WorkspaceTheme.resolve(id)
            XCTAssertEqual(theme.id, id)
            XCTAssertEqual(theme.terminalPalette?.count, 16, id)
            XCTAssertEqual(theme.roles?.count, WorkspaceTheme.Role.allCases.count, id)
            XCTAssertEqual(theme.syntax?.count, WorkspaceTheme.SyntaxToken.allCases.count, id)
            let file = try ThemeFiles.theme(Data(ThemeFiles.json(theme).utf8), name: id)
            XCTAssertEqual(file.id, "file-\(id)")
            XCTAssertEqual(ThemeFiles.json(file), ThemeFiles.json(theme))
            XCTAssertNil(ThemeGallery.source(of: theme))
            XCTAssertEqual(ThemeGallery.source(of: file), "File")
        }
        XCTAssertEqual(WorkspaceTheme.resolve("everforest-near-black"), .classic)
    }

    func testBlackThemeLayersAndTextContrast() {
        for (_, id) in variants {
            let theme = WorkspaceTheme.resolve(id)
            let background = Self.lightness(theme.background)
            XCTAssertLessThan(background, 5, id)
            let layers = [theme.surface, theme.raised, theme.color(.selection)]
            for (lower, upper) in zip([theme.background] + layers, layers) {
                XCTAssertGreaterThanOrEqual(Self.lightness(upper) - Self.lightness(lower), 3.5, id)
            }
            let backgrounds = [theme.background, theme.surface, theme.color(.sidebar), theme.color(.selection), theme.color(.addedLine), theme.color(.removedLine), theme.code]
            for base in backgrounds {
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.text), base), 7, "\(id) text on \(base)")
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.secondaryText), base), 4.5, "\(id) secondary text on \(base)")
            }
            for base in backgrounds + [theme.raised] {
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.mutedText), base), 3, "\(id) muted text on \(base)")
            }
            for base in [theme.code, theme.color(.addedLine), theme.color(.removedLine)] {
                for (token, color) in ReviewPage.syntaxColors(theme) {
                    XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(color, base), 4.5, "\(id) \(token) on \(base)")
                }
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.codeComment), base), 4.5, "\(id) comment on \(base)")
            }
            for (slot, color) in (theme.terminalPalette ?? []).enumerated() where slot != 0 {
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(color, theme.terminal), 3, "\(id) ANSI \(slot)")
            }
        }
    }

    func testBlackThemeStatusesStayPerceptuallyDistinct() {
        let roles: [WorkspaceTheme.Role] = [.attention, .working, .success, .danger, .unread]
        for (_, id) in variants {
            let theme = WorkspaceTheme.resolve(id)
            for (index, role) in roles.enumerated() {
                let color = theme.color(role)
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(color, theme.color(.sidebar)), 4.5, "\(id) \(role)")
                for other in roles.dropFirst(index + 1) {
                    let distance = Self.deltaE2000(Self.lab(color), Self.lab(theme.color(other)))
                    XCTAssertGreaterThanOrEqual(distance, 16, "\(id) \(role) and \(other)")
                }
            }
        }
    }

    func testAttentionPanelLiftsOnlyNearBlackBackgrounds() {
        let nearBlack = Set(variants.map(\.variant) + ["black", "midnight"])
        let alreadyVisible: Set<String> = ["nord-black", "rose-pine-black"]
        for theme in WorkspaceTheme.allCases {
            let tint = theme.attentionPanelOpacity()
            let attention = theme.color(.attention), background = theme.background
            let fill = WorkspaceTheme.mix(attention, background, tint.fill)
            let border = WorkspaceTheme.mix(attention, background, tint.border)
            if nearBlack.contains(theme.id) {
                XCTAssertTrue((9...12).contains(Self.lightness(fill)), "\(theme.id) fill \(fill)")
                XCTAssertGreaterThanOrEqual(Self.lightness(fill) - Self.lightness(background), 5.9, theme.id)
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(attention, fill), 4.5, theme.id)
            }
            if nearBlack.contains(theme.id) && !alreadyVisible.contains(theme.id) {
                XCTAssertGreaterThan(tint.fill, 0.07, theme.id)
                XCTAssertGreaterThan(tint.border, 0.25, theme.id)
            } else {
                XCTAssertEqual(tint.fill, 0.07, theme.id)
                XCTAssertEqual(tint.border, 0.25, theme.id)
                XCTAssertEqual(fill, WorkspaceTheme.mix(attention, background, 0.07), theme.id)
                XCTAssertEqual(border, WorkspaceTheme.mix(attention, background, 0.25), theme.id)
            }
        }
    }

    func testAttentionTintUsesTheSurfaceOfReviewMessages() {
        let theme = WorkspaceTheme.black
        let onSurface = theme.attentionPanelOpacity(over: theme.surface)
        XCTAssertGreaterThan(onSurface.fill, 0.07)
        XCTAssertLessThan(onSurface.fill, theme.attentionPanelOpacity().fill)
        XCTAssertEqual(WorkspaceTheme.midnight.attentionPanelOpacity(over: WorkspaceTheme.midnight.surface).fill, 0.07)
    }

    private static let dimLightFamilies: [[WorkspaceTheme]] = [
        [.catppuccinLatte, .catppuccinLatteDim],
        [.everforestLight, .everforestLightDim, .everforestLightDimmer, .everforestLightDusk],
        [.flexokiLight, .flexokiLightDim],
        [.solarizedLight, .overcast],
    ]

    func testDimLightVariantsKeepTheirPlaceAndFileIDs() throws {
        let gallery = ThemeGallery(WorkspaceTheme.allCases, columns: 4)
        let light = try XCTUnwrap(gallery.groups.first { $0.title == "Light" }).themes
        for family in Self.dimLightFamilies {
            let index = try XCTUnwrap(light.firstIndex(of: family[0]))
            XCTAssertEqual(Array(light.dropFirst(index).prefix(family.count)), family)
            for theme in family.dropFirst() {
                let file = try ThemeFiles.theme(Data(ThemeFiles.json(theme).utf8), name: theme.id)
                XCTAssertEqual(file.id, "file-\(theme.id)")
                XCTAssertEqual(ThemeFiles.json(file), ThemeFiles.json(theme))
                XCTAssertEqual(theme.roles?.count, WorkspaceTheme.Role.allCases.count, theme.id)
                XCTAssertEqual(theme.syntax?.count, WorkspaceTheme.SyntaxToken.allCases.count, theme.id)
            }
        }
    }

    func testEverforestLightSelectionStandsOutOnRowsAndTabs() {
        let theme = WorkspaceTheme.everforestLight
        let selection = theme.color(.selection)
        for base in [theme.color(.sidebar), theme.surface, theme.raised, theme.background] {
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(selection, base), 1.15, "Selection \(selection) contrast on \(base)")
            let distance = Self.deltaE2000(Self.lab(selection), Self.lab(base))
            XCTAssertGreaterThanOrEqual(distance, 8, "Selection \(selection) ΔE00 on \(base)")
        }
        XCTAssertGreaterThan(WorkspaceTheme.contrast(theme.color(.text), selection), 7)
        XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(theme.color(.secondaryText), selection), 4.5)
    }

    func testDimLightThemeLayersAndStatusesStayDistinct() {
        let roles: [WorkspaceTheme.Role] = [.attention, .working, .success, .danger, .unread]
        for theme in Self.dimLightFamilies.flatMap({ $0.dropFirst() }) {
            let background = Self.lightness(theme.background)
            XCTAssertTrue((75...90).contains(background), theme.id)
            XCTAssertGreaterThan(Self.lightness(theme.surface) - background, 3, theme.id)
            XCTAssertGreaterThan(background - Self.lightness(theme.color(.sidebar)), 3, theme.id)
            XCTAssertGreaterThan(Self.lightness(theme.color(.selection)) - Self.lightness(theme.color(.sidebar)), 7, theme.id)
            for (index, role) in roles.enumerated() {
                let color = theme.color(role)
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(color, theme.color(.sidebar)), 4.5, "\(theme.id) \(role)")
                for other in roles.dropFirst(index + 1) {
                    let distance = Self.deltaE2000(Self.lab(color), Self.lab(theme.color(other)))
                    XCTAssertGreaterThanOrEqual(distance, 20, "\(theme.id) \(role) and \(other)")
                }
            }
        }
    }

    func testOnlyDimLightBuiltInsUseDimLightControls() {
        let dimThemes = Self.dimLightFamilies.flatMap { $0.dropFirst() }
        let dimIDs = Set(dimThemes.map(\.id))
        XCTAssertEqual(Set(WorkspaceTheme.allCases.filter(\.usesDimLightControls).map(\.id)), dimIDs)
        XCTAssertFalse(WorkspaceTheme.everforestLightDusk.duplicate().usesDimLightControls)
    }

    func testDimLightNeedsYouFillAndOutlineStayVisibleWithLegacyOpacity() {
        for theme in Self.dimLightFamilies.flatMap({ $0.dropFirst() }) {
            let tint = theme.attentionPanelOpacity()
            let attention = theme.color(.attention)
            let fill = WorkspaceTheme.mix(attention, theme.background, tint.fill)
            let border = WorkspaceTheme.mix(attention, fill, tint.border)
            XCTAssertEqual(tint.fill, 0.07, theme.id)
            XCTAssertEqual(tint.border, 0.25, theme.id)
            XCTAssertGreaterThan(Self.lightness(theme.background) - Self.lightness(fill), 3, theme.id)
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(border, theme.background), 1.5, theme.id)
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(attention, fill), 4.5, theme.id)
        }
    }

    func testAttentionTintUsesTheInboxSidebarBackground() {
        for theme in WorkspaceTheme.allCases where Self.lightness(theme.color(.sidebar)) >= 6 {
            let sidebar = theme.color(.sidebar), attention = theme.color(.attention)
            let tint = theme.attentionPanelOpacity(over: sidebar)
            let fill = WorkspaceTheme.mix(attention, sidebar, tint.fill)
            let legacyFill = WorkspaceTheme.mix(attention, sidebar, 0.07)
            XCTAssertEqual(tint.fill, 0.07, theme.id)
            XCTAssertEqual(tint.border, 0.25, theme.id)
            XCTAssertEqual(fill, legacyFill, theme.id)
            XCTAssertEqual(WorkspaceTheme.mix(attention, fill, tint.border), WorkspaceTheme.mix(attention, legacyFill, 0.25), theme.id)
        }
        let nord = WorkspaceTheme.nordBlack
        XCTAssertEqual(nord.attentionPanelOpacity().fill, 0.07)
        let sidebar = nord.color(.sidebar)
        let tint = nord.attentionPanelOpacity(over: sidebar)
        let fill = WorkspaceTheme.mix(nord.color(.attention), sidebar, tint.fill)
        XCTAssertGreaterThan(tint.fill, 0.07)
        XCTAssertTrue((9...12).contains(Self.lightness(fill)))
        let dusk = WorkspaceTheme.everforestLightDusk
        let lightTint = dusk.attentionPanelOpacity(over: dusk.color(.sidebar))
        XCTAssertEqual(lightTint.fill, 0.07)
        XCTAssertEqual(lightTint.border, 0.25)
    }

    func testInboxTextOnlyRaisesContrastOnDimLightAndVeryDarkThemes() {
        for theme in WorkspaceTheme.allCases {
            let ink = theme.inboxReadableInk("808080", over: "777777")
            if theme.usesDimLightControls || Self.lightness(theme.background) < 6 {
                XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(ink, "777777"), 4.5, theme.id)
                XCTAssertEqual(theme.inboxReadableInk("000000", over: "ffffff"), "000000", theme.id)
            } else {
                XCTAssertEqual(ink, "808080", theme.id)
            }
        }
    }

    private static func lightness(_ hex: String) -> Double { lab(hex).x }

    private static func lab(_ hex: String) -> SIMD3<Double> {
        let rgb = UInt32(hex, radix: 16)!
        func linear(_ shift: UInt32) -> Double {
            let channel = Double((rgb >> shift) & 255) / 255
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        let red = linear(16), green = linear(8), blue = linear(0)
        func transform(_ value: Double) -> Double {
            value > 216.0 / 24389 ? cbrt(value) : (value * (24389.0 / 27) + 16) / 116
        }
        let x = transform((0.4124564 * red + 0.3575761 * green + 0.1804375 * blue) / 0.95047)
        let y = transform(0.2126729 * red + 0.7151522 * green + 0.0721750 * blue)
        let z = transform((0.0193339 * red + 0.1191920 * green + 0.9503041 * blue) / 1.08883)
        return SIMD3(116 * y - 16, 500 * (x - y), 200 * (y - z))
    }

    /// CIEDE2000 with unit weights and hue in degrees.
    private static func deltaE2000(_ first: SIMD3<Double>, _ second: SIMD3<Double>) -> Double {
        func chromaFactor(_ c: Double) -> Double { sqrt(pow(c, 7) / (pow(c, 7) + pow(25, 7))) }
        func radians(_ angle: Double) -> Double { angle * .pi / 180 }
        func cosDegrees(_ angle: Double) -> Double { cos(radians(angle)) }
        func hue(_ a: Double, _ b: Double) -> Double {
            let degrees = atan2(b, a) * 180 / .pi
            return degrees < 0 ? degrees + 360 : degrees
        }
        let meanOriginalChroma = (hypot(first.y, first.z) + hypot(second.y, second.z)) / 2
        let scale = 1 + 0.5 * (1 - chromaFactor(meanOriginalChroma))
        let a1 = first.y * scale, a2 = second.y * scale
        let c1 = hypot(a1, first.z), c2 = hypot(a2, second.z)
        let h1 = hue(a1, first.z), h2 = hue(a2, second.z)
        let hueDifference = h2 - h1
        var deltaHue = hueDifference, meanHue = (h1 + h2) / 2
        if c1 * c2 == 0 {
            deltaHue = 0
            meanHue = h1 + h2
        } else if abs(hueDifference) > 180 {
            deltaHue += hueDifference > 180 ? -360 : 360
            meanHue += meanHue < 180 ? 180 : -180
        }
        let deltaL = second.x - first.x, deltaC = c2 - c1
        let deltaH = 2 * sqrt(c1 * c2) * sin(radians(deltaHue / 2))
        let meanLightness = (first.x + second.x) / 2, meanChroma = (c1 + c2) / 2
        let hueWeight = 1 - 0.17 * cosDegrees(meanHue - 30) + 0.24 * cosDegrees(2 * meanHue)
            + 0.32 * cosDegrees(3 * meanHue + 6) - 0.20 * cosDegrees(4 * meanHue - 63)
        let lightnessOffset = pow(meanLightness - 50, 2)
        let lightness = deltaL / (1 + 0.015 * lightnessOffset / sqrt(20 + lightnessOffset))
        let chroma = deltaC / (1 + 0.045 * meanChroma)
        let hue = deltaH / (1 + 0.015 * meanChroma * hueWeight)
        let rotation = -2 * chromaFactor(meanChroma) * sin(radians(60 * exp(-pow((meanHue - 275) / 25, 2))))
        return sqrt(lightness * lightness + chroma * chroma + hue * hue + rotation * chroma * hue)
    }
}
