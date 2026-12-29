import AppKit

/// Lets focus-dependent layout wait out a mouse gesture without changing its event routing.
public final class MouseGestureWindow: NSWindow {
    /// Let AppKit continue to the main menu before a focused web view can
    /// claim a workspace shortcut for asynchronous handling.
    public var prefersMainMenu: ((NSEvent) -> Bool)?

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if attachedSheet == nil, prefersMainMenu?(event) == true { return false }
        return super.performKeyEquivalent(with: event)
    }

    private struct Press {
        let button: Int
        let timestamp: TimeInterval
        let checksRelease: Bool
    }

    private var press: Press?
    private var completions: [() -> Void] = []
    private var releaseCheck: Timer?
    private var settle: DispatchWorkItem?
    private var releasedBy: NSEvent?

    public var holdsMouseGestureLayout: Bool { !completions.isEmpty }

    /// A blank click cannot begin a double-click selection. Release after WebKit
    /// has identified it, provided no newer press has started in this window.
    public func finishBlankClick(_ event: NSEvent) {
        guard releasedBy === event else { return }
        finish()
    }

    /// Schedules a completion if the window is still handling a press.
    public func afterMouseGesture(_ completion: @escaping () -> Void) -> Bool {
        guard press != nil else { return false }
        completions.append(completion)
        checkForConsumedRelease()
        return true
    }

    public override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            settle?.cancel()
            releasedBy = nil
            releaseCheck?.invalidate()
            releaseCheck = nil
            press = Press(button: event.buttonNumber, timestamp: event.timestamp,
                          checksRelease: NSApp.currentEvent === event || buttonIsDown(event.buttonNumber))
            checkForConsumedRelease()
            super.sendEvent(event)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            super.sendEvent(event)
            if let press, press.button == event.buttonNumber { end(press, releasedBy: event) }
        case .keyDown where event.keyCode == 53:
            super.sendEvent(event)
            cancelMouseGesture()
        default:
            super.sendEvent(event)
        }
    }

    public override func resignKey() {
        super.resignKey()
        cancelMouseGesture()
    }

    private func cancelMouseGesture() {
        press = nil
        releaseCheck?.invalidate()
        releaseCheck = nil
        finish()
    }

    private func buttonIsDown(_ button: Int) -> Bool { NSEvent.pressedMouseButtons & (1 << button) != 0 }

    /// A menu, drag session or nested AppKit tracking loop can consume mouseUp.
    private func checkForConsumedRelease() {
        guard releaseCheck == nil, !completions.isEmpty, let press, press.checksRelease else { return }
        releaseCheck = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                if !self.buttonIsDown(press.button) { self.end(press) }
            }
        }
    }

    private func end(_ press: Press, releasedBy event: NSEvent? = nil) {
        self.press = nil
        releaseCheck?.invalidate()
        releaseCheck = nil
        guard !completions.isEmpty else { return }
        // Keep the same target for the second press of a double-click too.
        let multiClick = press.button == 0 ? NSEvent.doubleClickInterval : 0
        let delay = max(0, press.timestamp + multiClick - ProcessInfo.processInfo.systemUptime)
        releasedBy = event
        let work = DispatchWorkItem { [weak self] in self?.finish() }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func finish() {
        settle?.cancel()
        settle = nil
        releasedBy = nil
        let done = completions
        completions.removeAll()
        done.forEach { $0() }
    }
}
