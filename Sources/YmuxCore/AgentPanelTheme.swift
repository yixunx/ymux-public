import Foundation

extension WorkspaceTheme {
    public var agentPanelBackground: String { color(.agentPanel) }

    /// Keep the sidebar's hue and direction. Outside the 3–5 L* band aim for
    /// its midpoint, measuring the actual 8-bit result, including near black.
    var automaticAgentPanelBackground: String {
        let side = color(.sidebar)
        let base = Self.lightness(background)
        let delta = Self.lightness(side) - base
        var toward = side
        if abs(delta) < 0.5 || (delta > 0 && base > 95) { toward = "000000" }
        if base < 3 && Self.lightness(toward) <= base {
            toward = Self.lightness(surface) - base > 1 ? surface : "ffffff"
        }
        let minimum = base < 3 ? 4.5 : 3.0
        if toward == side, (minimum...5).contains(abs(delta)) { return side }
        return Self.stepped(background, toward: toward, by: max(4, minimum))
    }

    /// A local copy for the Chat UI inspector. Never store the derived colors
    /// on the source theme, whose ID and terminal colors stay unchanged.
    public func agentPanelTheme(increasedContrast: Bool = false) -> Self {
        agentPanelPalette(increasedContrast: increasedContrast).theme
    }

    /// The band and emphasis ink are presentation-only, never theme file fields.
    public func agentPanelPalette(increasedContrast: Bool = false) -> (theme: Self, band: String, strong: String) {
        let panel = agentPanelBackground
        let lightness = Self.lightness(panel)
        func apart(_ hex: String, _ distance: Double) -> Bool {
            abs(Self.lightness(hex) - lightness) >= distance
        }
        let text = color(.text)
        var result = self
        result.background = panel
        if isLightAppearance && Self.lightness(surface) > Self.lightness(background) {
            // Dim light themes have raised cards brighter than the discussion.
            result.surface = Self.stepped(panel, toward: text, by: 3.5)
        } else if !apart(surface, 2.5) {
            result.surface = isLightAppearance && apart(background, 2.5)
                ? background : Self.stepped(panel, toward: text, by: 4)
        }
        if !apart(code, 2) { result.code = apart(background, 2) ? background : result.surface }

        var colors = roles ?? [:]
        // Pin roles derived from the discussion before changing its base and ink.
        for role in [Role.sidebar, .selection, .addedLine, .removedLine] {
            colors[role.rawValue] = color(role)
        }
        colors[Role.agentPanel.rawValue] = panel
        let border = color(.border)
        colors[Role.border.rawValue] = apart(border, 4) ? border : Self.stepped(panel, toward: text, by: 6)

        let surfaces = [result.surface, result.code, color(.addedLine), color(.removedLine), color(.selection)]
        func calibrate(_ role: Role, keep: Double, floor: Double) {
            let ink = color(role)
            let current = Self.contrast(ink, panel)
            if current < floor {
                // For a mid-grey override even the better endpoint may fall short of AAA.
                let pole = Self.contrast("000000", panel) >= Self.contrast("ffffff", panel) ? "000000" : "ffffff"
                colors[role.rawValue] = Self.firstMix(pole, ink) { Self.contrast($0, panel) >= floor }
                return
            }
            let target = max(floor, keep * Self.contrast(ink, background))
            guard !increasedContrast, current > target else {
                colors[role.rawValue] = ink
                return
            }
            // Soften only as far as the other surfaces allow. Protect any
            // pre-existing contrast below the target on a nested surface too.
            let limits = surfaces.map { min(floor, Self.contrast(ink, $0)) }
            colors[role.rawValue] = Self.firstMix(ink, panel) { candidate in
                Self.contrast(candidate, panel) >= target && zip(surfaces, limits).allSatisfy {
                    Self.contrast(candidate, $0.0) >= $0.1
                }
            }
        }
        calibrate(.text, keep: 0.85, floor: 7)
        calibrate(.secondaryText, keep: 0.88, floor: 4.5)
        calibrate(.mutedText, keep: 1, floor: 3)
        for role in [Role.link, .attention, .danger, .working, .success] {
            calibrate(role, keep: 1, floor: min(4.5, Self.contrast(color(role), background)))
        }
        let panelText = colors[Role.text.rawValue] ?? text
        let lift = Self.lightness(result.surface) > lightness ? result.surface : "ffffff"
        let band = Self.stepped(panel, toward: isLightAppearance ? panelText : lift, by: isLightAppearance ? 3.5 : 6)
        let pole = Self.contrast("000000", panel) >= Self.contrast("ffffff", panel) ? "000000" : "ffffff"
        func readable(_ color: String, floor: Double = 4.5) -> String {
            func meets(_ candidate: String) -> Bool {
                Self.contrast(candidate, panel) >= floor && Self.contrast(candidate, band) >= floor
            }
            return meets(color) ? color : Self.firstMix(pole, color, satisfying: meets)
        }
        for role in [Role.text, .secondaryText, .mutedText, .link, .danger, .attention] {
            let floor = role == .text ? 7.0 : role == .mutedText ? 3.0 : 4.5
            colors[role.rawValue] = readable(colors[role.rawValue] ?? color(role), floor: floor)
        }
        result.roles = colors
        let ink = result.color(.text), danger = result.color(.danger), warning = result.color(.attention)
        let tokens = ReviewPage.syntaxColors(self)
        func pick(_ names: [String], avoiding: [(String, Double)], fallback: String) -> String {
            for name in names {
                guard let raw = tokens[name] else { continue }
                let candidate = readable(raw)
                if avoiding.allSatisfy({ Self.deltaE2000(candidate, $0.0) >= $0.1 }) { return candidate }
            }
            return fallback
        }
        var syntax = syntax ?? [:]
        let codeInk = pick(["string", "builtin", "constant", "tag", "title"],
                           avoiding: [(danger, 15), (warning, 12), (ink, 12)], fallback: ink)
        syntax["string"] = codeInk
        syntax["title"] = pick(["title", "constant", "keyword", "tag", "builtin"],
                               avoiding: [(danger, 15), (warning, 15), (codeInk, 12), (ink, 10)], fallback: ink)
        syntax["bullet"] = pick(["bullet", "constant", "tag"], avoiding: [(danger, 15)], fallback: result.color(.secondaryText))
        result.syntax = syntax
        let strong = Self.contrast(text, panel) >= Self.contrast(ink, panel) ? text : ink
        return (result, band, strong)
    }

    /// Shift only the header, starting at this pane's own background.
    public func focusedHeaderBackground(from base: String, increasedContrast: Bool) -> String {
        Self.stepped(base, toward: color(.text), by: increasedContrast ? 10 : (isLightAppearance ? 4 : 5))
    }

    /// CIE L* from the same linearized sRGB luminance used for WCAG contrast.
    static func lightness(_ hex: String) -> Double {
        let y = relativeLuminance(hex)
        return y <= 216.0 / 24389 ? y * 24389 / 27 : 116 * cbrt(y) - 16
    }

    private static func stepped(_ base: String, toward: String, by distance: Double) -> String {
        let start = lightness(base)
        let end = lightness(toward)
        let near = abs(end - start) < distance
        // Continue from the target to black or white if it is too close.
        let pole = end <= start ? "000000" : "ffffff"
        return firstMix(near ? pole : toward, near ? toward : base) { abs(lightness($0) - start) >= distance }
    }

    /// The smallest fraction of a over b that meets the requested bound.
    private static func firstMix(_ a: String, _ b: String, satisfying test: (String) -> Bool) -> String {
        var low = 0.0, high = 1.0
        for _ in 0..<12 {
            let mid = (low + high) / 2
            if test(mix(a, b, mid)) { high = mid } else { low = mid }
        }
        return mix(a, b, high)
    }
}

// Perceptual separation of syntax and status colors in D65 sRGB.
// CIEDE2000, unit weighting factors, hue angles in degrees.
extension WorkspaceTheme {
    static func deltaE2000(_ first: String, _ second: String) -> Double {
        func lab(_ hex: String) -> (Double, Double, Double) {
            let (r, g, b) = linearRGB(hex)
            func f(_ t: Double) -> Double { t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116 }
            let x = f((0.4124*r + 0.3576*g + 0.1805*b) / 0.95047)
            let y = f(0.2126*r + 0.7152*g + 0.0722*b)
            let z = f((0.0193*r + 0.1192*g + 0.9505*b) / 1.08883)
            return (116*y - 16, 500*(x - y), 200*(y - z))
        }
        func chromaFactor(_ c: Double) -> Double {
            let seventh = pow(c, 7)
            return sqrt(seventh / (seventh + pow(25.0, 7.0)))
        }
        let rad = Double.pi / 180
        func hue(_ x: Double, _ y: Double) -> Double {
            let angle = atan2(y, x) / rad
            return angle < 0 ? angle + 360 : angle
        }
        let (l1, a1, b1) = lab(first), (l2, a2, b2) = lab(second)
        let gain = 1 + 0.5 * (1 - chromaFactor((hypot(a1, b1) + hypot(a2, b2)) / 2))
        let c1 = hypot(gain*a1, b1), c2 = hypot(gain*a2, b2), c = (c1 + c2) / 2
        let h1 = hue(gain*a1, b1), h2 = hue(gain*a2, b2)
        var angle = h2 - h1, h = h1 + h2
        if c1*c2 == 0 {
            angle = 0
        } else {
            if abs(angle) > 180 {
                angle += angle > 0 ? -360 : 360
                h += h < 360 ? 360 : -360
            }
            h /= 2
        }
        let t = 1 - 0.17*cos((h-30)*rad) + 0.24*cos(2*h*rad) + 0.32*cos((3*h+6)*rad) - 0.20*cos((4*h-63)*rad)
        let rotation = -2 * chromaFactor(c) * sin(60 * exp(-pow((h - 275) / 25, 2)) * rad)
        let light = pow((l1 + l2) / 2 - 50, 2)
        let dl = (l2 - l1) / (1 + 0.015 * light / sqrt(20 + light))
        let dc = (c2 - c1) / (1 + 0.045 * c)
        let dh = 2 * sqrt(c1*c2) * sin(angle * rad / 2) / (1 + 0.015 * c * t)
        return sqrt(dl*dl + dc*dc + dh*dh + rotation*dc*dh)
    }
}
