import SwiftUI
import YmuxCore

extension NSColor {
    convenience init(themeHex: String) {
        let value = UInt32(themeHex, radix: 16) ?? 0
        self.init(srgbRed: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255, blue: CGFloat(value & 255) / 255, alpha: 1)
    }
}
extension WorkspaceTheme {
    var backgroundColor: Color { Color(nsColor: NSColor(themeHex: background)) }
    var canvasColor: Color { Color(nsColor: NSColor(themeHex: canvas)) }
    var accentColor: Color { Color(nsColor: NSColor(themeHex: accent)) }
    var surfaceColor: Color { Color(nsColor: NSColor(themeHex: surface)) }
    var raisedColor: Color { Color(nsColor: NSColor(themeHex: raised)) }
    func color(_ role: Role) -> Color { Color(nsColor: NSColor(themeHex: color(role))) }
    var sidebarColor: Color { color(.sidebar) }
    var selectionColor: Color { color(.selection) }
    var focusColor: Color { color(.focus) }
    var textColor: Color { color(.text) }
    var secondaryTextColor: Color { color(.secondaryText) }
    var mutedTextColor: Color { color(.mutedText) }
    var borderColor: Color { color(.border) }
    var linkColor: Color { color(.link) }
    var attentionColor: Color { color(.attention) }
    var workingColor: Color { color(.working) }
    var unreadColor: Color { color(.unread) }
    var successColor: Color { color(.success) }
    var dangerColor: Color { color(.danger) }
    /// White or near-black, whichever reads on the role's fill (#216).
    func labelColor(on role: Role) -> Color { Color(nsColor: NSColor(themeHex: WorkspaceTheme.label(on: color(role)))) }
    /// The system appearance that matches the theme, for SwiftUI and AppKit (#213).
    var colorScheme: ColorScheme { isLightAppearance ? .light : .dark }
    var appearance: NSAppearance? { NSAppearance(named: isLightAppearance ? .aqua : .darkAqua) }
}

extension View {
    @ViewBuilder func dimLightButton(_ theme: WorkspaceTheme) -> some View {
        if theme.usesDimLightControls {
            buttonStyle(FilledButtonStyle(fill: theme.surfaceColor, label: theme.textColor))
        } else {
            self
        }
    }

    @ViewBuilder func dimLightSheet(_ theme: WorkspaceTheme) -> some View {
        if theme.usesDimLightControls {
            scrollContentBackground(.hidden).presentationBackground(theme.surfaceColor)
        } else {
            self
        }
    }

    /// A prominent button filled with the theme's attention color, for actions the user
    /// owes (#216). The label turns dark on a light fill such as Monokai's orange.
    func attentionProminent(_ theme: WorkspaceTheme) -> some View {
        buttonStyle(FilledButtonStyle(fill: theme.attentionColor, label: theme.labelColor(on: .attention)))
    }
}

/// A button drawn in the given fill and label colors. The system's prominent style
/// always draws a white label and turns grey while the app is inactive, so it can't
/// keep a theme color readable (#216).
struct FilledButtonStyle: ButtonStyle {
    let fill: Color
    let label: Color
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size
    func makeBody(configuration: Configuration) -> some View {
        let small = size == .small || size == .mini
        return configuration.label
            .font(.system(size: small ? 11 : 13))
            .foregroundStyle(label)
            .padding(.horizontal, small ? 8 : 10).padding(.vertical, small ? 2.5 : 3.5)
            .background(RoundedRectangle(cornerRadius: 5).fill(fill).brightness(configuration.isPressed ? -0.08 : 0))
            .opacity(enabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: 5))
    }
}

private struct WorkspaceThemeKey: EnvironmentKey { static let defaultValue = WorkspaceTheme.classic }
extension EnvironmentValues {
    /// The user's palette, applied to every surface of the new interface.
    var workspaceTheme: WorkspaceTheme {
        get { self[WorkspaceThemeKey.self] }
        set { self[WorkspaceThemeKey.self] = newValue }
    }
}
