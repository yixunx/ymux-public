import Foundation

/// Built-in IDs stay stable; custom palettes are complete values stored in settings.
public struct WorkspaceTheme: Codable, Equatable, Identifiable, Sendable {
    public var rawValue: String
    public var id: String { rawValue }
    public var title: String
    public var background: String
    public var canvas: String
    public var terminal: String
    public var surface: String
    public var raised: String
    public var accent: String
    public var code: String
    public var foreground: String
    /// Optional 16 ANSI colors (0–15) for embedded terminals; nil keeps Ghostty's default palette.
    public var terminalPalette: [String]? = nil
    /// Colors for interface roles (#181), keyed by `Role`. A missing role is derived
    /// from the base colors, so older custom themes keep working.
    public var roles: [String: String]? = nil
    /// Optional colors for code in the review, keyed by `SyntaxToken`. A missing token uses
    /// the terminal palette on a dark code background, or the default colors otherwise.
    public var syntax: [String: String]? = nil

    /// The kinds of code token the review colors. Comments use the `codeComment` role.
    public enum SyntaxToken: String, CaseIterable, Identifiable {
        case keyword, title, constant, string, builtin, tag, bullet
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .keyword: "Keywords and types"
            case .title: "Function and class names"
            case .constant: "Numbers, literals and attributes"
            case .string: "Strings"
            case .builtin: "Built-ins and symbols"
            case .tag: "Tags and selectors"
            case .bullet: "List bullets"
            }
        }
    }

    /// What each interface color is for. Before #181 one accent did all of these,
    /// so a vivid accent such as Monokai's pink covered the selection, focus rings,
    /// icons and links.
    public enum Role: String, CaseIterable, Identifiable {
        case sidebar, agentPanel, selection, focus, text, secondaryText, mutedText, border, link, attention, needsYouBadge, oldestNeedsYouBadge, working, unread, success, danger
        /// The review's diff rows and code comments (#206).
        case addedLine, removedLine, codeComment
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .sidebar: "Sidebar background"
            case .agentPanel: "Agent panel background"
            case .selection: "Selected row"
            case .focus: "Keyboard focus"
            case .text: "Text"
            case .secondaryText: "Secondary text"
            case .mutedText: "Muted text"
            case .border: "Borders"
            case .link: "Links"
            case .attention: "Needs you"
            case .needsYouBadge: "Needs you badge"
            case .oldestNeedsYouBadge: "Oldest Needs you badge"
            case .working: "Working"
            case .unread: "Unread"
            case .success: "Done"
            case .danger: "Errors"
            case .addedLine: "Added lines in diffs"
            case .removedLine: "Removed lines in diffs"
            case .codeComment: "Comments in code"
            }
        }
    }
    /// The role's color as six hex digits: the theme's own, or one derived from its base colors.
    public func color(_ role: Role) -> String {
        if let value = roles?[role.rawValue], let hex = Self.normalizedHex(value) { return hex }
        switch role {
        case .sidebar: return background
        case .agentPanel: return automaticAgentPanelBackground
        case .selection: return Self.mix(accent, background, 0.3)
        case .focus, .link, .unread: return accent
        case .text: return foreground
        case .secondaryText: return Self.mix(color(.text), background, 0.65)
        case .mutedText: return Self.mix(color(.text), background, 0.45)
        case .border: return Self.mix(color(.text), background, 0.14)
        case .attention: return "ff9f0a"
        case .needsYouBadge: return color(.attention)
        case .oldestNeedsYouBadge: return Self.mix(color(.needsYouBadge), color(.mutedText), 0.34)
        case .working, .success: return "30d158"
        case .danger: return "ff453a"
        case .addedLine: return Self.mix(color(.success), background, 0.16)
        case .removedLine: return Self.mix(color(.danger), background, 0.16)
        case .codeComment:
            // A terminal palette's bright black, as its editor does; else the secondary text,
            // or on a light code background a grey between text and background.
            if let p = terminalPalette, p.count == 16, let hex = Self.normalizedHex(p[8]) { return hex }
            return isLight(code) ? Self.mix(color(.text), code, 0.6) : color(.secondaryText)
        }
    }
    /// The fill of a Needs-you badge, from the newest request (`age` 0) to the oldest (1).
    public func needsYouBadge(age: Double) -> String {
        Self.mix(color(.needsYouBadge), color(.oldestNeedsYouBadge), 1 - min(max(age, 0), 1))
    }
    /// Whether a color reads as light (weighted sRGB components over 0.55, so text on it should be dark).
    public func isLight(_ hex: String) -> Bool {
        let value = UInt32(Self.normalizedHex(hex) ?? "000000", radix: 16) ?? 0
        return (0.2126 * Double((value >> 16) & 255) + 0.7152 * Double((value >> 8) & 255) + 0.0722 * Double(value & 255)) / 255 > 0.55
    }
    /// Whether the interface should use the light system appearance: true when the
    /// workspace background is light (#213). Native controls, scroll bars and system
    /// text colors then take their light variants, so dark text stays readable.
    public var isLightAppearance: Bool { isLight(background) }
    /// Dim light built-ins use their surface color for controls that would otherwise be white.
    public var usesDimLightControls: Bool {
        isLightAppearance && !isCustom && !id.hasPrefix(ThemeFiles.idPrefix)
            && Self.contrast("ffffff", background) > 1.25
    }
    /// How much of the muted text color fills a quiet chip. Muted text is a mid grey, so
    /// the amount that suits a dark background makes a heavy blob on a light one, with
    /// the chip's dark text hard to read on it (#241).
    public var chipFillOpacity: Double { isLightAppearance ? 0.2 : 0.6 }
    /// Whether embedded terminals have a light background.
    public var isLightTerminal: Bool { isLight(terminal) }
    /// The Needs you tint on the workspace background or on a card such as a review message.
    public func attentionPanelOpacity(over base: String? = nil) -> (fill: Double, border: Double) {
        let base = base ?? background
        let luminance = Self.relativeLuminance(base)
        let legacyFill = 0.07, legacyBorder = 0.25
        // Below L* 6, a 7% tint can disappear into the background. Aim for L* 10
        // or 6 points above the base. Cap the fill at 25% so it stays a muted tint.
        guard luminance < 6 / (24389.0 / 27) else { return (legacyFill, legacyBorder) }
        let targetLightness = max(10, luminance * (24389.0 / 27) + 6)
        let target = pow((targetLightness + 16) / 116, 3)
        let attention = color(.attention)
        func tintLuminance(_ opacity: Double) -> Double {
            Self.relativeLuminance(Self.mix(attention, base, opacity))
        }
        guard Self.relativeLuminance(attention) > target, tintLuminance(legacyFill) < target else {
            return (legacyFill, legacyBorder)
        }
        var low = legacyFill, high = legacyBorder
        for _ in 0..<8 {
            let middle = (low + high) / 2
            if tintLuminance(middle) < target { low = middle } else { high = middle }
        }
        return (high, legacyBorder + (high - legacyFill))
    }
    static func linearRGB(_ hex: String) -> (Double, Double, Double) {
        let value = UInt32(normalizedHex(hex) ?? "000000", radix: 16) ?? 0
        func linear(_ shift: UInt32) -> Double {
            let c = Double((value >> shift) & 255) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return (linear(16), linear(8), linear(0))
    }
    static func relativeLuminance(_ hex: String) -> Double {
        let (r, g, b) = linearRGB(hex)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
    /// WCAG contrast ratio of two colors, from 1 (same) to 21 (black on white).
    public static func contrast(_ a: String, _ b: String) -> Double {
        let (x, y) = (relativeLuminance(a), relativeLuminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
    /// Inbox keeps its original ink on other themes. On very dark and dim light themes it
    /// raises only colors whose contrast falls below 4.5:1 against the surface behind them.
    public var adjustsInboxTextContrast: Bool {
        usesDimLightControls || Self.relativeLuminance(background) < 6 / (24389.0 / 27)
    }
    public func inboxReadableInk(_ foreground: String, over base: String) -> String {
        guard adjustsInboxTextContrast, Self.contrast(foreground, base) < 4.5 else { return foreground }
        let ink = Self.contrast("000000", base) >= Self.contrast("ffffff", base) ? "000000" : "ffffff"
        var low = 0.0, high = 1.0
        for _ in 0..<8 {
            let middle = (low + high) / 2
            if Self.contrast(Self.mix(ink, foreground, middle), base) < 4.5 { low = middle } else { high = middle }
        }
        return Self.mix(ink, foreground, high)
    }
    /// The label color for text on a filled control or badge (#216): white, as system
    /// buttons draw it, unless white falls under 4.5:1 and near-black reads better,
    /// as on Monokai's light orange.
    public static func label(on fill: String) -> String {
        let white = contrast("ffffff", fill), dark = contrast(darkLabel, fill)
        return white >= 4.5 || white >= dark ? "ffffff" : darkLabel
    }
    public static let darkLabel = "111111"
    /// `amount` of `a` over `b`, in sRGB.
    public static func mix(_ a: String, _ b: String, _ amount: Double) -> String {
        let x = UInt32(normalizedHex(a) ?? "000000", radix: 16) ?? 0, y = UInt32(normalizedHex(b) ?? "000000", radix: 16) ?? 0
        func channel(_ shift: UInt32) -> UInt32 { UInt32((Double((x >> shift) & 255) * amount + Double((y >> shift) & 255) * (1 - amount)).rounded()) }
        return String(format: "%02x%02x%02x", channel(16), channel(8), channel(0))
    }
    public var isCustom: Bool { rawValue.hasPrefix("custom-") && UUID(uuidString: String(rawValue.dropFirst(7))) != nil }

    public static let classic = Self(rawValue: "classic", title: "Classic", background: "1e2023", canvas: "0e1413", terminal: "101712", surface: "25282d", raised: "2c3036", accent: "6dcbb1", code: "111318", foreground: "e5eee7",
                                     roles: ["sidebar": "191b1e", "selection": "2d4640"])
    public static let graphite = Self(rawValue: "graphite", title: "Graphite", background: "181818", canvas: "181818", terminal: "181818", surface: "242424", raised: "303030", accent: "a9c7ff", code: "181818", foreground: "e5e7eb",
                                      roles: ["sidebar": "131313", "selection": "33393f", "mutedText": "7d7e80"])
    public static let black = Self(rawValue: "black", title: "Pure Black", background: "000000", canvas: "000000", terminal: "000000", surface: "111111", raised: "1b1b1b", accent: "b9cfff", code: "000000", foreground: "e5e7eb",
                                   roles: ["selection": "232833", "border": "222222"])
    public static let midnight = Self(rawValue: "midnight", title: "Midnight", background: "0b1020", canvas: "0b1020", terminal: "0b1020", surface: "141d33", raised: "1e2a44", accent: "b1afff", code: "0b1020", foreground: "e5e7eb",
                                      roles: ["sidebar": "080c18", "selection": "262d52", "mutedText": "767a86"])
    /// Sublime Text's Monokai: the editor's background and text, its darker sidebar,
    /// grey-olive selection and brown comment grey for the chrome, and its syntax
    /// colors only where something needs to stand out. Pink marks primary actions, so unread
    /// is cyan and errors a lighter pink: Sublime's own pink is too dark for error text and
    /// would make an unread dot read as an error.
    /// Cards, headers and diff rows are darker than Sublime's panels (#206): its
    /// `3e3d32`/`49483e` made the workspace look washed out, and its `75715e` comments
    /// were hard to read on added lines, so code comments use a lighter olive grey.
    public static let monokai = Self(rawValue: "monokai", title: "Monokai", background: "272822", canvas: "272822", terminal: "272822", surface: "32332b", raised: "3e3d32", accent: "f92672", code: "1e1f1c", foreground: "f8f8f2",
                                     terminalPalette: ["272822", "f92672", "a6e22e", "e6db74", "66d9ef", "ae81ff", "a1efe4", "f8f8f2",
                                                       "75715e", "f92672", "a6e22e", "e6db74", "66d9ef", "ae81ff", "a1efe4", "f9f8f5"],
                                     roles: ["sidebar": "1e1f1c", "selection": "49483e", "focus": "a59f85", "text": "f8f8f2", "secondaryText": "cfcfc2", "mutedText": "8f8a72",
                                             "border": "3e3d32", "link": "66d9ef", "attention": "fd971f", "working": "a6e22e", "unread": "66d9ef", "success": "a6e22e", "danger": "ff6a95",
                                             "addedLine": "2e361e", "removedLine": "382026", "codeComment": "a59f85"])
    /// GitHub's light interface: Primer's canvas, text, border and status colors, with
    /// GitHub's green for primary actions and blue for links and focus. The terminal
    /// palette is GitHub Light Default's, whose yellow and white are dark enough to read
    /// on white, unlike Ghostty's default palette. Needs-you badges use Primer's yellow
    /// and fade to nearly neutral: fading the darker attention color toward the muted text
    /// kept its lightness and only turned it olive.
    public static let githubLight = Self(rawValue: "github-light", title: "GitHub Light", background: "ffffff", canvas: "ffffff", terminal: "ffffff", surface: "f6f8fa", raised: "eaeef2", accent: "1f883d", code: "f6f8fa", foreground: "1f2328",
                                         terminalPalette: ["24292f", "cf222e", "116329", "4d2d00", "0969da", "8250df", "1b7c83", "6e7781",
                                                           "57606a", "a40e26", "1a7f37", "633c01", "218bff", "a475f9", "3192aa", "8c959f"],
                                         roles: ["sidebar": "f6f8fa", "selection": "ddf4ff", "focus": "0969da", "text": "1f2328", "secondaryText": "59636e", "mutedText": "6e7781",
                                                 "border": "d0d7de", "link": "0969da", "attention": "9a6700", "needsYouBadge": "d4a72c", "oldestNeedsYouBadge": "e8e7de", "working": "1a7f37", "unread": "0969da", "success": "1a7f37", "danger": "cf222e",
                                                 "addedLine": "e6ffec", "removedLine": "ffebe9", "codeComment": "59636e"])
    public static let allCases: [Self] = [.classic, .graphite, .black, .midnight, .monokai, .githubLight] + adapted
    public static func resolve(_ value: String?) -> Self { let id = value.flatMap { retiredIDs[$0] } ?? value; return allCases.first { $0.rawValue == id } ?? .classic }
    public func duplicate(title: String? = nil) -> Self {
        var copy = self; copy.rawValue = "custom-" + UUID().uuidString; copy.title = title ?? String(self.title.prefix(55)) + " copy"
        return copy
    }
    public static func normalizedHex(_ text: String) -> String? {
        var hex = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, hex.unicodeScalars.allSatisfy({ (48...57).contains($0.value) || (65...70).contains($0.value) || (97...102).contains($0.value) }) else { return nil }
        return hex.lowercased()
    }
    public func validatedCustomTheme() throws -> Self {
        guard isCustom else { throw YmuxError.message("Duplicate a built-in theme before editing it") }
        return try validatedColors()
    }
    /// The theme with a checked title and normalized colors; throws on anything that isn't six hex digits.
    public func validatedColors() throws -> Self {
        var result = self; result.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.title.isEmpty, result.title.count <= 60 else { throw YmuxError.message("Use a theme name of 1–60 characters") }
        for key in [\Self.background, \Self.canvas, \Self.terminal, \Self.surface, \Self.raised, \Self.accent, \Self.code, \Self.foreground] {
            guard let hex = Self.normalizedHex(result[keyPath: key]) else { throw YmuxError.message("Use six hexadecimal digits for each color, such as #1E2023") }
            result[keyPath: key] = hex
        }
        if let roles = result.roles {
            var checked: [String: String] = [:]
            for (key, value) in roles {
                guard Role(rawValue: key) != nil else { throw YmuxError.message("Unknown theme color \(key)") }
                guard let hex = Self.normalizedHex(value) else { throw YmuxError.message("Use six hexadecimal digits for each color, such as #1E2023") }
                checked[key] = hex
            }
            result.roles = checked.isEmpty ? nil : checked
        }
        if let syntax = result.syntax {
            var checked: [String: String] = [:]
            for (key, value) in syntax {
                guard SyntaxToken(rawValue: key) != nil else { throw YmuxError.message("Unknown syntax color \(key)") }
                guard let hex = Self.normalizedHex(value) else { throw YmuxError.message("Use six hexadecimal digits for each color, such as #1E2023") }
                checked[key] = hex
            }
            result.syntax = checked.isEmpty ? nil : checked
        }
        if let palette = result.terminalPalette {
            let colors = palette.compactMap(Self.normalizedHex)
            guard colors.count == 16, palette.count == 16 else { throw YmuxError.message("Use 16 hexadecimal terminal palette colors") }
            result.terminalPalette = colors
        }
        return result
    }
}

public extension AgentProvider {
    /// Whether a terminal started under one theme shows the wrong colors under `theme`.
    /// Codex reads the terminal's colors once, at startup, and paints its message and
    /// composer blocks from them, so they stay until its client restarts. Only a change
    /// between light and dark makes them wrong; a block from another dark theme still
    /// reads as a block. Claude repaints when the terminal reports a theme change.
    func colorsAreStale(startedOnLightTerminal: Bool, theme: WorkspaceTheme) -> Bool {
        self == .codex && startedOnLightTerminal != theme.isLightTerminal
    }
}

public extension Settings {
    /// Built-in themes, then saved custom themes, then themes from files in the themes folder (#207).
    var workspaceThemes: [WorkspaceTheme] {
        var ids = Set(WorkspaceTheme.allCases.map(\.id))
        return WorkspaceTheme.allCases + (customThemes ?? []).compactMap { value in
            guard let theme = try? value.validatedCustomTheme(), ids.insert(theme.id).inserted else { return nil }
            return theme
        } + ThemeFiles.loaded.filter { ids.insert($0.id).inserted }
    }
    var workspaceTheme: WorkspaceTheme {
        let id = theme.flatMap { WorkspaceTheme.retiredIDs[$0] } ?? theme
        return workspaceThemes.first { $0.id == id } ?? .classic
    }

    /// What pages draw with from a client's own settings: the theme (by ID, with saved custom
    /// themes), the text sizes and discussion width, and the Review tab's diff layout (#308).
    /// A remote host's view carries the Mac's, and rebuilds when this changes (#305).
    struct ClientAppearance: Equatable {
        let theme: String?
        let customThemes: [WorkspaceTheme]?
        let discussionTextSize: Double, terminalTextSize: Double, discussionWidth: Double
        let reviewSideBySide: Bool
    }
    var clientAppearance: ClientAppearance {
        ClientAppearance(theme: theme, customThemes: customThemes, discussionTextSize: discussionTextSize, terminalTextSize: terminalTextSize, discussionWidth: discussionWidth,
                         reviewSideBySide: reviewsSideBySide)
    }
}

@MainActor public extension Coordinator {
    func saveCustomTheme(_ value: WorkspaceTheme) throws {
        let theme = try value.validatedCustomTheme(), before = state
        var themes = state.settings.customThemes ?? []
        themes.removeAll { $0.id == theme.id }; themes.append(theme)
        state.settings.customThemes = themes; state.settings.theme = theme.id
        do { try persist("theme.saved") } catch { state = before; throw error }
    }
    func deleteCustomTheme(_ id: String) throws {
        guard state.settings.customThemes?.contains(where: { $0.id == id }) == true else { throw YmuxError.message("Choose a custom theme to delete") }
        let before = state
        state.settings.customThemes?.removeAll { $0.id == id }
        if state.settings.theme == id { state.settings.theme = WorkspaceTheme.classic.id }
        do { try persist("theme.deleted") } catch { state = before; throw error }
    }
}
