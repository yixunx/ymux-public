import AppKit
import SwiftUI
import YmuxCore

#if DEBUG || YMUX_PROBE
/// Dev check of the Codex connection popover (#445): with `YMUX_CAPTURE_CONNECTION=1` and
/// `YMUX_CAPTURE_OUT`, it opens the popover whenever the connection state changes and saves
/// it (`connection-N.png`) with the window (`window-N.png`), logging the state to
/// `connection.log`. Files written to the output folder press the popover's buttons, as a
/// person would: `interrupt` (the first blocking turn's Interrupt), `retry` (the first
/// agent not restored: Try Again), `archive` (that agent's Archive), `reconnect`
/// (Reconnect), `shot` (a capture now); `STOP` ends it.
@MainActor enum ConnectionCapture {
    static var enabled: Bool { ProcessInfo.processInfo.environment["YMUX_CAPTURE_CONNECTION"] == "1" && CaptureHarness.out != nil }

    static func run(model: any WorkspaceHost, show: @escaping (Bool) -> Void) async {
        guard enabled, let out = CaptureHarness.out else { return }
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let fm = FileManager.default
        var count = 0, last = ""
        func log(_ line: String) {
            let entry = ISO8601DateFormatter().string(from: Date()) + " " + line + "\n"
            let url = out.appendingPathComponent("connection.log")
            if let handle = try? FileHandle(forWritingTo: url) { handle.seekToEndOfFile(); handle.write(Data(entry.utf8)); try? handle.close() }
            else { try? entry.write(to: url, atomically: true, encoding: .utf8) }
        }
        func name(_ row: WorkspaceView.BlockingTurn) -> String { row.title + (row.turn.subagent.map { " " + $0 } ?? "") }
        while !fm.fileExists(atPath: out.appendingPathComponent("STOP").path) {
            let view = model.view
            var forced = false
            for command in ["interrupt", "retry", "archive", "reconnect", "shot"] where fm.fileExists(atPath: out.appendingPathComponent(command).path) {
                try? fm.removeItem(at: out.appendingPathComponent(command))
                let stopped = view.state.sessions.first { !$0.archived && view.restoreFailures[$0.id]?.stopped == true }
                do {
                    switch command {
                    case "interrupt": if let row = view.turnsBlockingDrain.first(where: { $0.session != nil }) { log("press Interrupt: \(name(row))"); try await model.interruptBlockingTurn(row.id) }
                    case "retry": if let s = stopped { log("press Try Again: \(s.title)"); _ = try await model.refresh(s.id) }
                    case "archive": if let s = stopped { log("archive: \(s.title)"); try model.archiveSettledSession(s.id) }
                    case "reconnect": log("press Reconnect"); try await model.connect()
                    default: break
                    }
                } catch { log("\(command) failed: \(error.localizedDescription)") }
                forced = true
            }
            let current = model.view
            let blocking = current.turnsBlockingDrain.map(name)
            let stopped = current.state.sessions.filter { !$0.archived && current.restoreFailures[$0.id]?.stopped == true }.map { "\($0.title) (\(current.restoreFailures[$0.id]?.reason ?? ""))" }
            let agents = current.state.sessions.filter { !$0.threadID.isEmpty }.map { "\($0.title)=\($0.activity)\($0.activeTurn == nil ? "" : "+turn")\($0.archived ? "/archived" : "")" }
            let state = "status=\(current.connectionStatus) draining=\(current.hostDraining) detail=\(current.connectionDetail) blocking=\(blocking) notRestored=\(stopped) agents=\(agents)"
            if state != last || forced, count < 40 {
                last = state; count += 1
                log("[\(count)] " + state)
                show(true); await CaptureHarness.wait(1.5)
                shotPopover("connection-\(count)")
                await CaptureHarness.shot("window-\(count)")
                show(false)
            }
            await CaptureHarness.wait(2)
        }
        log("stopped")
    }

    /// The popover is a window of its own, which `CaptureHarness.shot` leaves out.
    static func shotPopover(_ name: String) {
        guard let out = CaptureHarness.out,
              let window = NSApp.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }),
              let frame = window.contentView?.superview ?? window.contentView,
              let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
        frame.cacheDisplay(in: frame.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name + ".png"))
    }
}
#endif
