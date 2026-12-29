import AppKit
import YmuxCore

#if DEBUG || YMUX_PROBE
/// Drives the goal manager's and quick chat's pages from files, for background checks (#479).
/// `YMUX_CAPTURE_OUT=<out> YMUX_CAPTURE_PAST_SESSIONS=1`; write one command to `<out>/cmd`, then
/// wait for it to disappear. See docs/development.md.
@MainActor enum PastSessionsCapture {
    static var enabled: Bool { ProcessInfo.processInfo.environment["YMUX_CAPTURE_PAST_SESSIONS"] == "1" }
    /// `page` handles what the window's own state is needed for; false when it doesn't know the command.
    static func run(out: URL, page: (String, String) async -> Bool) async {
        let file = out.appendingPathComponent("cmd"), log = out.appendingPathComponent("capture.log")
        func note(_ text: String) {
            let line = Data((text + "\n").utf8)
            if let handle = try? FileHandle(forWritingTo: log) { handle.seekToEndOfFile(); handle.write(line); try? handle.close() } else { try? line.write(to: log) }
        }
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        note("READY window \(window?.windowNumber ?? 0)")
        while true {
            await CaptureHarness.wait(0.1)
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 1).map(String.init)
            let name = parts.first ?? "", value = parts.count > 1 ? parts[1] : ""
            switch name {
            case "quit": try? FileManager.default.removeItem(at: file); NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0); return
            case "shot": await CaptureHarness.shot(value); note("shot \(value)")
            case "size":
                let size = value.split(separator: "x").compactMap { Double($0) }
                if size.count == 2, let window { window.setFrame(NSRect(x: window.frame.minX, y: window.frame.minY, width: size[0], height: size[1]), display: true) }
                await CaptureHarness.wait(0.8); note("size \(window?.frame.size ?? .zero)")
            default: note(await page(name, value) ? "ok \(text)" : "unknown \(text)")
            }
            try? FileManager.default.removeItem(at: file)
        }
    }
    /// Saves what the window's alert says, and clicks the button with this title.
    static func clickAlert(_ title: String, text: URL) -> Bool {
        guard let content = window?.attachedSheet?.contentView else { return false }
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let views = all(content)
        try? views.compactMap { ($0 as? NSTextField)?.stringValue ?? ($0 as? NSButton).map { "[\($0.title)]" } }.joined(separator: "\n").write(to: text, atomically: true, encoding: .utf8)
        guard let button = views.lazy.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else { return false }
        button.performClick(nil); return true
    }
    /// One key, sent to the window as its first responder gets it.
    static func press(_ key: String) {
        let keys: [String: (UInt16, Int)] = ["up": (126, NSUpArrowFunctionKey), "down": (125, NSDownArrowFunctionKey), "left": (123, NSLeftArrowFunctionKey), "right": (124, NSRightArrowFunctionKey), "return": (36, 13)]
        guard let (code, character) = keys[key], let window, let scalar = UnicodeScalar(character) else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let text = String(Character(scalar))
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: key == "return" ? [] : [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { continue }
            window.sendEvent(event)
        }
    }
    static var window: NSWindow? { NSApp.windows.first { $0.title != "Settings" && $0.isVisible && $0.frame.width > 500 } }
    /// The window's sidebar split, whose first divider a drag of the sidebar's edge moves (#489).
    static var splitView: NSSplitView? {
        window?.contentView.flatMap { WorkspaceKeyboard.descendants($0).lazy.compactMap { $0 as? NSSplitView }.first }
    }
    /// The sidebar's width and its first rows; with YMUX_CAPTURE_GROUPS set, also where each
    /// top button is (its `dest:` capture marker), in the outline's coordinates (#489).
    static func writeSidebarState(to file: URL) {
        guard let root = window?.contentView,
              let outline = WorkspaceKeyboard.descendants(root).lazy.compactMap({ $0 as? NSOutlineView }).first else {
            try? "no outline\n".write(to: file, atomically: true, encoding: .utf8); return
        }
        var lines = ["sidebar \(Int(outline.enclosingScrollView?.frame.width ?? 0)) outline \(Int(outline.bounds.width)) rows \(outline.numberOfRows) selected \(outline.selectedRow)"]
        for row in 0..<min(8, outline.numberOfRows) {
            let rect = outline.rect(ofRow: row)
            lines.append("row \(row) \((outline.item(atRow: row) as? SidebarOutlineItem)?.id ?? "-") y \(Int(rect.minY)) height \(Int(rect.height))")
        }
        for marker in WorkspaceKeyboard.descendants(outline).compactMap({ $0 as? SidebarCaptureIdentity }) where marker.id.hasPrefix("dest:") {
            let frame = marker.convert(marker.bounds, to: outline)
            lines.append("button \(marker.id) x \(Int(frame.minX)) y \(Int(frame.minY)) w \(Int(frame.width)) h \(Int(frame.height))")
        }
        try? (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }
}
#endif
