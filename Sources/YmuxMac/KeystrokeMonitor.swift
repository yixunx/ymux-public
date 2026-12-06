import AppKit
import YmuxCore

/// Tells `ViewRefresh` when the user types in a ymux window (#121), from a local key-down monitor.
@MainActor public final class KeystrokeMonitor {
    private var monitor: Any?

    /// Starts reporting keystrokes to `refresh` for as long as it exists.
    public static func install(on refresh: ViewRefresh) {
        refresh.keystrokeMonitor = KeystrokeMonitor(refresh)
    }

    private init(_ refresh: ViewRefresh) {
        // Plain typing only: shortcuts such as ⌘↩ (send) should show their result at once.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak refresh] event in
            if event.modifierFlags.intersection([.command, .control]).isEmpty { refresh?.keyPressed() }
            return event
        }
    }
    isolated deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}
