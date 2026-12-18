import Foundation

/// Whether the user is typing in a ymux window, for work that can wait for a pause (#121).
///
/// Keystrokes share the main thread with everything else, so a keystroke that arrives
/// while the sidebar rebuilds, or a remote host's changes are swapped in, waits for them.
/// The sidebar's projection and a remote host's batches wait for a pause in typing, or at
/// most `maxDelay`. Views no longer wait: each body redraws only when what it read
/// changes (`ViewTracking`), which costs little enough to do at once.
@MainActor public final class ViewRefresh {
    /// A pause this long ends a typing burst.
    static let pause: TimeInterval = 0.25
    /// Work that waits for a pause never waits longer than this.
    static let longestDelay: TimeInterval = 2
    /// The longest wait while the user types without any pause: `longestDelay` for
    /// the app's own host, `RemoteHost.remoteMaxDelay` for a remote host's (step 6b). The
    /// first pause in typing (`pause`) ends it either way.
    public var maxDelay: TimeInterval = ViewRefresh.longestDelay
    var ownLastKey = Date.distantPast
    /// Another refresh whose key presses count as this one's: a remote host's follows the
    /// app's own (one keystroke monitor for the whole app).
    public weak var keySource: ViewRefresh?
    var lastKey: Date {
        get { keySource.map { max($0.lastKey, ownLastKey) } ?? ownLastKey }
        set { ownLastKey = newValue }
    }
    /// The app's keystroke source, kept as long as this object (YmuxMac's `KeystrokeMonitor`).
    public var keystrokeMonitor: AnyObject?

    public init() {}

    /// The user typed a key without ⌘ or ⌃; the app's keystroke monitor calls this.
    public func keyPressed() { lastKey = Date() }

    /// When the user last typed a key, for the stall log (#485).
    public var lastKeyAt: Date { lastKey }

    /// Whether redraws should wait now.
    public var typing: Bool { Date().timeIntervalSince(lastKey) < Self.pause }
}
