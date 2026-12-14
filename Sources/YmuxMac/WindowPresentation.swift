import AppKit

/// Automatic Dev presentation can order a window behind other apps without taking the keyboard.
public enum WindowPresentation {
    case automatic
    case userInitiated

    public static let staysBehind = staysBehind(in: ProcessInfo.processInfo.environment,
                                                channel: Bundle.main.object(forInfoDictionaryKey: "YmuxChannel") as? String)

    static func staysBehind(in environment: [String: String], channel: String?) -> Bool {
        channel != "release" && environment["YMUX_STAY_BEHIND"] == "1"
    }

    public func allowsKeyWindow(staysBehind: Bool = WindowPresentation.staysBehind) -> Bool {
        !staysBehind || self == .userInitiated
    }

    // AppKit can look for a key window when content or a child panel is
    // attached, before show() orders it behind. Keep the restriction in
    // effect until the user brings Dev forward, including on a reused window.
    static func allowsAuxiliaryFocus(staysBehind: Bool, active: Bool) -> Bool {
        !staysBehind || active
    }

    @MainActor public static var allowsAuxiliaryFocus: Bool {
        allowsAuxiliaryFocus(staysBehind: staysBehind, active: NSApp.isActive)
    }

    /// A phone restart already asked on the phone. Dev automation must not enter a
    /// modal loop, even when quitting would normally ask about running agents.
    public static func shouldConfirmQuit(remote: Bool, staysBehind: Bool = WindowPresentation.staysBehind) -> Bool {
        !remote && !staysBehind
    }

    @MainActor public func show(_ window: NSWindow?, activateApp: Bool = false) {
        guard allowsKeyWindow() else {
            window?.orderBack(nil)
            return
        }
        window?.makeKeyAndOrderFront(nil)
        if activateApp { NSApp.activate(ignoringOtherApps: true) }
    }
}

/// Settings and capture windows must be ineligible for automatic focus
/// from construction, including during the first SwiftUI layout pass.
public final class AuxiliaryWindow: NSWindow {
    public override var canBecomeKey: Bool { WindowPresentation.allowsAuxiliaryFocus && super.canBecomeKey }
    public override var canBecomeMain: Bool { WindowPresentation.allowsAuxiliaryFocus && super.canBecomeMain }
}

public final class AuxiliaryPanel: NSPanel {
    public override var canBecomeKey: Bool { WindowPresentation.allowsAuxiliaryFocus && super.canBecomeKey }
    public override var canBecomeMain: Bool { WindowPresentation.allowsAuxiliaryFocus && super.canBecomeMain }
}
