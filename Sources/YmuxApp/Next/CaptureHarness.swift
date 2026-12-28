import AppKit
import SwiftUI
import WebKit
import YmuxMac

#if DEBUG || YMUX_PROBE
/// Screenshot and live-check harness for Dev builds (compiled out of releases).
/// Inert unless YMUX_CAPTURE_OUT is set; see docs/development.md.
@MainActor enum CaptureHarness {
    static var out: URL? { ProcessInfo.processInfo.environment["YMUX_CAPTURE_OUT"].map { URL(fileURLWithPath: $0) } }
    static func wait(_ seconds: Double = 1.5) async { try? await Task.sleep(for: .seconds(seconds)) }
    /// Types into an embedded terminal through its key handling, as a person
    /// would (live checks only). Knows the keys `/tasks`, x, Return and Escape need.
    static func keys(_ view: NSView, _ text: String) async {
        let codes: [Character: UInt16] = ["a": 0, "s": 1, "x": 7, "t": 17, "k": 40, "/": 44, "\r": 36, "\u{1b}": 53]
        for character in text {
            guard let code = codes[character] else { continue }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window?.windowNumber ?? 0, context: nil, characters: String(character), charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: code) else { continue }
                if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
            }
            await wait(0.08)
        }
    }
    static func shot(_ name: String, window title: String? = nil, sheet: Bool = false) async {
        let match = sheet ? NSApp.windows.first { $0.isSheet && $0.isVisible }
            : NSApp.windows.first { title == nil ? $0.title != "Settings" && $0.isVisible && $0.frame.width > 700 : $0.title == title && $0.isVisible }
        guard let out, let window = match ?? NSApp.mainWindow else { return }
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        // The theme frame includes the titlebar and toolbar.
        guard let frame = window.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
        frame.cacheDisplay(in: frame.bounds, to: rep)
        func place(_ view: NSView) -> NSRect {
            var rect = view.convert(view.bounds, to: frame)
            if frame.isFlipped { rect.origin.y = frame.bounds.height - rect.maxY }
            return rect
        }
        func draw(_ image: NSImage, in rect: NSRect, clip: NSRect? = nil) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            if let clip { NSBezierPath(rect: clip).setClip() }
            image.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
        }
        func snapshot(_ web: WKWebView) async -> NSImage? {
            // A background window may never get another presentation update.
            let config = WKSnapshotConfiguration()
            config.afterScreenUpdates = !WindowPresentation.staysBehind
            return await withCheckedContinuation { c in web.takeSnapshot(with: config) { image, _ in c.resume(returning: image) } }
        }
        // Web views draw outside the window's cache, so they're added on top; inline apps (#356)
        // go last, over the discussion's page, as the window shows them: slot, then the app.
        let slots = descendants(frame).compactMap { $0 as? InlineAppSlotView }.filter { !$0.isHiddenOrHasHiddenAncestor }
        for web in descendants(frame).compactMap({ $0 as? WKWebView }) where !web.isHiddenOrHasHiddenAncestor && web.bounds.width > 1 && !slots.contains(where: { web.isDescendant(of: $0) }) {
            if let image = await snapshot(web) { draw(image, in: place(web)) }
        }
        for slot in slots {
            let clip = slot.superview.map(place)
            if let cached = slot.bitmapImageRepForCachingDisplay(in: slot.bounds) {
                slot.cacheDisplay(in: slot.bounds, to: cached)
                let image = NSImage(size: slot.bounds.size); image.addRepresentation(cached)
                draw(image, in: place(slot), clip: clip)
            }
            for web in descendants(slot).compactMap({ $0 as? WKWebView }) where web.bounds.width > 1 {
                if let image = await snapshot(web) { draw(image, in: place(web), clip: clip) }
            }
        }
        try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name + ".png"))
    }
    private static func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
}
#endif

extension View {
    /// Identifies rendered rows in the review and regroup capture logs.
    @ViewBuilder func sidebarCaptureID(_ id: String) -> some View {
        #if DEBUG || YMUX_PROBE
        if SidebarCaptureIdentity.enabled { background(SidebarCaptureMarker(id: id)) }
        else { self }
        #else
        self
        #endif
    }
}

#if DEBUG || YMUX_PROBE
private struct SidebarCaptureMarker: NSViewRepresentable {
    let id: String
    func makeNSView(context: Context) -> SidebarCaptureIdentity {
        let view = SidebarCaptureIdentity()
        view.id = id
        return view
    }
    func updateNSView(_ view: SidebarCaptureIdentity, context: Context) { view.id = id }
}

final class SidebarCaptureIdentity: NSView {
    static let enabled = {
        let environment = ProcessInfo.processInfo.environment
        return environment["YMUX_CAPTURE_OUT"] != nil
            && (environment["YMUX_CAPTURE_REVIEWS"] != nil || environment["YMUX_CAPTURE_REGROUP"] != nil || environment["YMUX_CAPTURE_GROUPS"] != nil)
    }()
    var id = ""
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#endif
