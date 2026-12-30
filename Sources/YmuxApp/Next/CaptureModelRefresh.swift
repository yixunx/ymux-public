import AppKit
import ScreenCaptureKit
import YmuxCore

#if DEBUG || YMUX_PROBE
extension CaptureHarness {
    /// The Settings window as a picture in the output folder; what went wrong, if anything did.
    static func settingsShot(_ name: String) async -> String? {
        guard let out, let window = NSApp.windows.first(where: { $0.title == "Settings" }) else { return "No Settings window" }
        guard #available(macOS 14.4, *) else { return "Needs macOS 14.4" }
        do {
            let content = try await SCShareableContent.currentProcess
            guard let target = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { return "The window isn't shared" }
            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * 2); config.height = Int(window.frame.height * 2)
            config.showsCursor = false; config.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config)
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name + ".png"))
            return nil
        } catch { return error.localizedDescription }
    }
    /// Uses only --model-refresh-fixture data and native NSButton actions.
    static func modelRefresh(_ model: Coordinator, root: URL) async {
        guard let out else { return }
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var lines: [String] = [], failures = 0
        func check(_ ok: Bool, _ message: String) {
            lines.append((ok ? "PASS " : "FAIL ") + message); if !ok { failures += 1 }
            try? lines.joined(separator: "\n").write(to: out.appendingPathComponent("model-refresh.log"), atomically: true, encoding: .utf8)
        }
        func until(_ condition: () -> Bool) async {
            for _ in 0..<300 { if condition() { return }; await wait(0.1) }
        }
        func buttons(_ view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons) }
        func controls() -> [NSButton] { NSApp.windows.first { $0.title == "Settings" }?.contentView.map(buttons) ?? [] }
        func snapshot(_ name: String) async { if let problem = await settingsShot(name) { check(false, "Screenshot: " + problem) } }
        let hosts = RemoteHosts.shared.hosts
        guard hosts.count == 2, let host = hosts.first(where: { $0.config.id == "issue-347-fixture" }) else { check(false, "Requires isolated #347 fixture only"); return }
        await until { host.isConnected }
        check(host.isConnected, "Private host connected")
        let instance = host.hello?.instanceID
        let config = root.appendingPathComponent("home/.pi/agent/models.json")
        NextSettingsWindow.shared.show(model: model, tab: .models)
        await wait(1)
        try? "[\"before\",\"after-all\"]".write(to: config, atomically: true, encoding: .utf8)
        check(!host.piModelCatalog.contains { $0.model == "fixture/after-all" }, "Added model absent before Refresh capabilities")
        // The page's only push button; its menus are pop-up buttons, and its other controls aren't NSButtons.
        func refreshButton() -> NSButton? { controls().first { !($0 is NSPopUpButton) } }
        let refresh = refreshButton()
        refresh?.performClick(nil)
        await wait(0.2)
        check(refresh?.isEnabled == false, "Refresh capabilities stays disabled while remote discovery is pending")
        await snapshot("models-loading")
        await until { host.view.availableModelChoices.contains { $0.model == "fixture/after-all" } && refreshButton()?.isEnabled == true }
        check(host.view.availableModelChoices.contains { $0.model == "fixture/after-all" }, "Refresh capabilities offers newly configured Pi model on host")
        check(refreshButton()?.isEnabled == true, "Refresh capabilities finishes after remote result")
        await wait(1)
        await snapshot("models-results")
        NextSettingsWindow.shared.show(model: model, tab: .remoteHosts)
        await wait(1)
        let hostButtons = controls()
        check((9...10).contains(hostButtons.count), "Checked two fixture host rows and native Refresh models buttons")
        try? "[\"before\",\"after-all\",\"after-host\"]".write(to: config, atomically: true, encoding: .utf8)
        if (9...10).contains(hostButtons.count) { hostButtons[2].performClick(nil) }
        await until { host.view.availableModelChoices.contains { $0.model == "fixture/after-host" } }
        check(host.view.availableModelChoices.contains { $0.model == "fixture/after-host" }, "Per-host Refresh models offers second newly configured model")
        await wait(1)
        await snapshot("host-refreshed")
        if (9...10).contains(controls().count) { let current = controls(); current[current.count - 3].performClick(nil) }
        await wait(0.5)
        await snapshot("host-offline")
        check(!FileManager.default.fileExists(atPath: root.appendingPathComponent("HOOK_RAN").path), "Neither button ran the installed update-agents hook")
        check(instance == host.hello?.instanceID, "Host daemon instance unchanged")
        try? host.view.availableModelChoices.map(\.id).joined(separator: "\n").write(to: out.appendingPathComponent("host-models.log"), atomically: true, encoding: .utf8)
        check(true, "FAILURES \(failures)")
        try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
    }
}
#endif
