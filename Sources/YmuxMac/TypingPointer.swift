import AppKit
import ObjectiveC

/// A text view hides the pointer at every key press, until the mouse moves, with
/// `+[NSCursor setHiddenUntilMouseMoves:]`. That waits for the window server each time, about
/// 1–1.5 ms a key. While the pointer is still hidden from the previous key, asking again
/// changes nothing, so the request is skipped until the pointer moves, a mouse button or the
/// scroll wheel is used, the app is switched, or two seconds have passed.
@MainActor public enum TypingPointer {
    /// Whether a request to hide the pointer needs to reach the window server.
    struct Requests {
        static let renewal: TimeInterval = 2
        private var hidden: (point: NSPoint, time: TimeInterval)?

        /// `hide` is the request; returns whether to send it on.
        mutating func send(hide: Bool, at point: NSPoint, now: TimeInterval) -> Bool {
            guard hide else { hidden = nil; return true }
            if let hidden, hidden.point == point, now - hidden.time < Self.renewal { return false }
            hidden = (point, now)
            return true
        }
        /// Something may have shown the pointer: the next request is sent.
        mutating func reset() { hidden = nil }
    }

    static var requests = Requests()
    private static var installed = false

    public static func install() {
        guard !installed else { return }
        installed = true
        let selector = #selector(NSCursor.setHiddenUntilMouseMoves(_:))
        guard let method = class_getClassMethod(NSCursor.self, selector) else { return }
        typealias Setter = @convention(c) (AnyClass, Selector, Bool) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        let replacement: @convention(block) (AnyClass, Bool) -> Void = { cls, hide in
            // Called on the main thread by AppKit; anywhere else, it's passed on unchanged.
            guard Thread.isMainThread else { original(cls, selector, hide); return }
            let send = MainActor.assumeIsolated { requests.send(hide: hide, at: NSEvent.mouseLocation, now: ProcessInfo.processInfo.systemUptime) }
            if send { original(cls, selector, hide) }
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        _ = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                                        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]) { event in
            MainActor.assumeIsolated { requests.reset() }
            return event
        }
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { requests.reset() } }
        }
    }
}
