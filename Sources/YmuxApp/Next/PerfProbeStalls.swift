import AppKit
import YmuxCore
import YmuxMac

#if DEBUG || YMUX_PROBE
extension PerfProbe {
    /// `YMUX_PERF_STALLS=<seconds>` (#485): the stall probe for a large workspace
    /// (`ymux-probe --perf-fixture --large-workspace`), run with maintenance as the app starts it.
    /// Unlike the typing probe it never takes the keyboard, so it runs with `YMUX_STAY_BEHIND=1`:
    /// the window stays behind, and its keys go from the app's event queue to the reply box
    /// through the window, not through the key window. Stand-in plugins poll the real loopback
    /// listener for the fixture's polled Claude sessions (`YMUX_PERF_PLUGINS`, default 30), and
    /// another thread measures how long the main thread takes to pick up queued work. Phases:
    /// idle, typing at 20 keys a second, and typing while agents stream output.
    static func stalls(model: Coordinator, seconds: Double, open: (String) -> Void, log: @escaping (String) -> Void) async {
        let env = ProcessInfo.processInfo.environment
        guard let goal = (model.state.goals ?? []).max(by: { ($0.ledgerEntries?.count ?? 0) < ($1.ledgerEntries?.count ?? 0) }) else { log("FAIL no goal"); return }
        open(goal.id)
        await CaptureHarness.wait(4)
        func views(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap(views) }
        guard let window = NSApp.windows.first(where: { $0.frame.width > 600 }) else { log("FAIL no window"); return }
        guard let editor = (window.contentView.map(views) ?? []).compactMap({ $0 as? NSTextView }).filter(\.isEditable).first(where: { $0.string.contains("REPLY_DRAFT") }) else { log("FAIL no reply editor"); return }
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        let workers = model.state.sessions.filter { $0.goalID == goal.id && !$0.manager && $0.provider == .codex }.map(\.id)
        let threads = workers.compactMap { id in model.state.sessions.first { $0.id == id }?.threadID }
        let polled = model.state.sessions.filter { $0.title.hasPrefix("Polled ") && !$0.archived }.map(\.id).prefix(Int(env["YMUX_PERF_PLUGINS"] ?? "") ?? 30)
        log("fixture goal=\(goal.title) goals=\(model.state.goals?.count ?? 0) sessions=\(model.state.sessions.count) polled=\(polled.count) key window=\(window.isKeyWindow) active=\(NSApp.isActive)")
        var plugins: FakePlugins?
        do {
            let endpoint = try await PerfFixture.connectFakePlugins(model, sessions: Array(polled))
            plugins = FakePlugins(endpoint: endpoint.endpoint, token: endpoint.token, plugins: endpoint.bindings.map { FakePlugins.Plugin(session: $0.session, binding: $0.binding, thread: $0.thread) }, toolEvery: 5)
            plugins?.start()
        } catch { log("FAIL stand-in plugins: \(error.localizedDescription)") }
        defer { plugins?.stop() }
        let ping = MainThreadPing(interval: 0.01); ping.start()
        defer { ping.stop() }
        let passes = MainThreadPasses(); passes.start()
        defer { passes.stop() }
        // Minutes in the background would let App Nap throttle the app; a user's busy app has none.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "stall probe")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        final class Keys: @unchecked Sendable { var latency: [Double] = []; var typed = 0; var posted = 0; var stop = false }
        var keys: Keys?
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak editor] event in
            guard event.characters == "x", event.modifierFlags.intersection([.command, .control]).isEmpty, let box = keys else { return event }
            box.latency.append((ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000); box.typed += 1
            // The window isn't key, so deliver the key as a key window would: to the reply box,
            // marked as typing (this monitor runs before the app's own, and ends the event here).
            model.viewRefresh.keyPressed()
            editor?.window?.sendEvent(event)
            return nil
        }
        defer { monitor.map(NSEvent.removeMonitor) }
        let initial = editor.string
        func phase(_ name: String, typing: Bool, output: Bool) async {
            editor.string = initial; editor.setSelectedRange(NSRange(location: (initial as NSString).length, length: 0))
            try? await Task.sleep(for: .milliseconds(500))
            _ = ping.take(); _ = model.perfCounters.take(); _ = passes.sampler.take(); plugins?.reset()
            let rebuilds = model.projection.rebuildDurations.count, before = (editor.string as NSString).length
            let box = Keys(); keys = typing ? box : nil
            let windowNumber = window.windowNumber
            if typing {
                Thread {
                    while !box.stop {
                        if let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7) {
                            NSApp.postEvent(key, atStart: false); box.posted += 1
                        }
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                }.start()
            }
            if output { for (n, id) in workers.enumerated() { if let i = model.state.sessions.firstIndex(where: { $0.id == id }) { model.state.sessions[i].activeTurn = "stall-turn-\(n)"; model.state.sessions[i].activity = "Running" } } }
            let start = Date()
            var token = 0
            while Date().timeIntervalSince(start) < seconds {
                if output { for thread in threads.prefix(10) { model.client.onNotification?("item/agentMessage/delta", ["threadId": thread, "delta": "token\(token) "]); token += 1 } }
                try? await Task.sleep(for: .milliseconds(100))
            }
            box.stop = true
            for _ in 0..<100 where box.typed < box.posted { try? await Task.sleep(for: .milliseconds(50)) }
            keys = nil
            if output { for id in workers { if let i = model.state.sessions.firstIndex(where: { $0.id == id }) { model.state.sessions[i].activeTurn = nil; model.state.sessions[i].activity = "Idle" } } }
            let elapsed = Date().timeIntervalSince(start)
            let counters = model.perfCounters.take(), traffic = plugins?.stats
            func ms(_ q: [Double]) -> String {
                let q = q.sorted()
                func pct(_ p: Double) -> Double { q.isEmpty ? 0 : q[min(q.count - 1, Int(Double(q.count) * p))] }
                return String(format: "n=%d p50=%.1f p99=%.1f max=%.1f ms", q.count, pct(0.5), pct(0.99), pct(1))
            }
            log("PHASE \(name) \(Int(elapsed)) s")
            if typing {
                let landed = (editor.string as NSString).length - before
                log((landed == box.typed && box.typed > 0 ? "  PASS" : "  FAIL") + " \(box.typed) keys handled, \(landed) reached the reply box")
                log("  key wait " + ms(box.latency) + " over16=\(box.latency.filter { $0 > 16 }.count) over50=\(box.latency.filter { $0 > 50 }.count) over150=\(box.latency.filter { $0 > 150 }.count)")
            }
            log("  main-thread wait " + MainThreadPing.summary(ping.take().map(\.wait)))
            if let traffic { log(String(format: "  plugin requests %.1f/s (%d failed), round trip ", Double(traffic.requests) / elapsed, traffic.failures) + ms(traffic.latencies.map { $0 * 1000 })) }
            log("  watchdogTick " + ms((counters.durations["watchdogTick"] ?? []).map { $0 * 1000 }))
            log(String(format: "  reconcileBackgroundGoals %.1f/s ", Double(counters.durations["reconcileBackgroundGoals"]?.count ?? 0) / elapsed) + ms((counters.durations["reconcileBackgroundGoals"] ?? []).map { $0 * 1000 }))
            let rebuilt = Array(model.projection.rebuildDurations.dropFirst(rebuilds)).map { $0 * 1000 }
            log(String(format: "  projection rebuilds %.1f/s ", Double(rebuilt.count) / elapsed) + ms(rebuilt))
            log(String(format: "  terminal CLI requests %.1f/s", Double(counters.counts["terminalCLIRequest"] ?? 0) / elapsed))
            for long in passes.sampler.take().prefix(4) { log("  LONGPASS " + long.report().replacingOccurrences(of: "\n", with: "\n  ")) }
        }
        await phase("idle", typing: false, output: false)
        await phase("typing", typing: true, output: false)
        await phase("typing+output", typing: true, output: true)
        log("key window=\(window.isKeyWindow) active=\(NSApp.isActive) (both should stay false)")
    }
}
#endif
