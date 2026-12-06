import Foundation
#if canImport(Combine)
import Combine
#endif

/// When the main window's views redraw for coordinator changes (#121).
///
/// Keystrokes and every redraw share the main thread, and a window-wide redraw
/// for agent activity takes tens of milliseconds, which a keystroke arriving
/// meanwhile must wait for. So while the user is typing, redraws wait for a
/// pause in typing, or at most `longestDelay`. Otherwise they happen at once.
/// Only drawing waits: the coordinator applies and saves every change
/// immediately, and actions always read its current state.
@MainActor public final class ViewRefresh: ObservableObject {
    #if !canImport(Combine)
    public let objectWillChange = ObservableObjectPublisher()  // Combine synthesizes this on macOS
    #endif
    /// A pause this long ends a typing burst.
    static let pause: TimeInterval = 0.25
    /// Views never fall further behind than this.
    static let longestDelay: TimeInterval = 2
    /// This refresh's longest wait while the user types without any pause: `longestDelay` for
    /// the app's own host, `RemoteHost.remoteMaxDelay` for a remote host's (step 6b). The
    /// first pause in typing (`pause`) shows the changes either way.
    public var maxDelay: TimeInterval = ViewRefresh.longestDelay
    var ownLastKey = Date.distantPast
    /// Another refresh whose key presses count as this one's: a remote host's follows the
    /// app's own (one keystroke monitor for the whole app).
    public weak var keySource: ViewRefresh?
    var lastKey: Date {
        get { keySource.map { max($0.lastKey, ownLastKey) } ?? ownLastKey }
        set { ownLastKey = newValue }
    }
    private var waitingSince: Date?
    private var scheduled = false
    private var subscription: AnyCancellable?
    /// The app's keystroke source, kept as long as this object (YmuxMac's `KeystrokeMonitor`).
    public var keystrokeMonitor: AnyObject?

    /// Follows a host's change notifications (`WorkspaceHost.changes`).
    public init(changes: ObservableObjectPublisher) {
        subscription = changes.sink { [weak self] _ in self?.changed() }
    }

    private var clientSubscriptions: [AnyCancellable] = []
    /// Also redraws, on the same schedule, when a client's own UI state changes (its
    /// selection and navigation requests, `WorkspaceUIState`), which used to be the
    /// coordinator's.
    public func follow(_ client: WorkspaceUIState) {
        clientSubscriptions.append(client.objectWillChange.sink { [weak self] _ in self?.changed() })
    }

    /// The user typed a key without ⌘ or ⌃; the app's keystroke monitor calls this.
    public func keyPressed() { lastKey = Date() }

    /// Whether redraws should wait now.
    public var typing: Bool { Date().timeIntervalSince(lastKey) < Self.pause }

    /// How long a change that happened `since` should still wait; zero to draw now.
    func delay(since start: Date, now: Date = Date()) -> TimeInterval {
        let quiet = now.timeIntervalSince(lastKey)
        guard quiet < Self.pause, now.timeIntervalSince(start) < maxDelay else { return 0 }
        return min(Self.pause - quiet, maxDelay - now.timeIntervalSince(start))
    }

    private func changed() {
        if waitingSince == nil { waitingSince = Date() }
        schedule()
    }
    private func schedule() {
        guard !scheduled, let start = waitingSince else { return }
        scheduled = true
        let wait = delay(since: start)
        let fire = { [weak self] in
            guard let self else { return }
            self.scheduled = false
            if self.delay(since: start) > 0 { self.schedule(); return }
            self.waitingSince = nil
            self.objectWillChange.send()
        }
        if wait <= 0 { DispatchQueue.main.async(execute: fire) } else { DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: fire) }
    }
}
