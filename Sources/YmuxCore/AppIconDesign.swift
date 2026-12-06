import Foundation

public enum AppIconDesign: String, CaseIterable, Identifiable {
    case paper, monogram
    public var id: String { rawValue }
    public var title: String { self == .paper ? "Paper" : "Monogram" }
    public var resourceName: String { "AppIcon-" + title }
}

extension Settings {
    /// Missing or unrecognized preferences use the packaged default.
    public var appIconDesign: AppIconDesign { appIcon.flatMap(AppIconDesign.init(rawValue:)) ?? .paper }
}
