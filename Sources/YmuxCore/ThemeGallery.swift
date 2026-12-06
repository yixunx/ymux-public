import Foundation

/// The theme picker in Settings (#262): every theme the app has — built-in, saved custom
/// or from a theme file — as a grid of previews, dark themes first, then light ones, each
/// group in the order `Settings.workspaceThemes` lists them. It is built from that list,
/// so a theme added there shows up in the picker with no change here.
public struct ThemeGallery: Equatable, Sendable {
    public struct Group: Equatable, Identifiable, Sendable {
        public var title: String
        public var themes: [WorkspaceTheme]
        public var id: String { title }
    }
    /// An arrow key while the picker has keyboard focus.
    public enum Move: Sendable { case left, right, up, down }

    public var groups: [Group]
    /// Tiles per row, which up and down move by.
    public var columns: Int

    public init(_ themes: [WorkspaceTheme], columns: Int) {
        self.columns = max(1, columns)
        groups = [Group(title: "Dark", themes: themes.filter { !$0.isLightAppearance }),
                  Group(title: "Light", themes: themes.filter(\.isLightAppearance))].filter { !$0.themes.isEmpty }
    }

    /// The theme an arrow key chooses after `id`, or nil at an edge. Left and right step
    /// through every theme in reading order, across groups. Up and down move a row and keep
    /// the column, continuing into the neighboring group's nearest row; a shorter row
    /// takes its last tile. An unknown `id` (a theme that went away) starts at the first theme.
    public func theme(after id: String, _ move: Move) -> String? {
        let all = groups.flatMap(\.themes)
        guard let flat = all.firstIndex(where: { $0.id == id }),
              let g = groups.firstIndex(where: { $0.themes.contains { $0.id == id } }),
              let i = groups[g].themes.firstIndex(where: { $0.id == id }) else { return all.first?.id }
        let column = i % columns
        func tile(_ group: Int, row: Int) -> String {
            let themes = groups[group].themes
            return themes[min(row * columns + column, themes.count - 1)].id
        }
        func lastRow(_ group: Int) -> Int { (groups[group].themes.count - 1) / columns }
        switch move {
        case .left: return flat > 0 ? all[flat - 1].id : nil
        case .right: return flat + 1 < all.count ? all[flat + 1].id : nil
        case .up:
            if i / columns > 0 { return tile(g, row: i / columns - 1) }
            return g > 0 ? tile(g - 1, row: lastRow(g - 1)) : nil
        case .down:
            if i / columns < lastRow(g) { return tile(g, row: i / columns + 1) }
            return g + 1 < groups.count ? tile(g + 1, row: 0) : nil
        }
    }

    /// Where a theme comes from, shown under its name; nil for a built-in theme.
    public static func source(of theme: WorkspaceTheme) -> String? {
        if theme.isCustom { return "Custom" }
        if theme.id.hasPrefix(ThemeFiles.idPrefix) { return "File" }
        return nil
    }
    /// What VoiceOver reads after a theme's name.
    public static func accessibilityDetail(of theme: WorkspaceTheme) -> String {
        let kind = theme.isLightAppearance ? "Light theme" : "Dark theme"
        switch source(of: theme) {
        case "Custom": return kind + ", custom"
        case "File": return kind + ", from a theme file"
        default: return kind
        }
    }
}
