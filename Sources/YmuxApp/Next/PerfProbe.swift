import AppKit
import WebKit
import YmuxCore
import YmuxProtocol
import YmuxMac

#if DEBUG || YMUX_PROBE
/// UI stress probe for Dev builds (#121; compiled out of releases). Inert unless
/// YMUX_PERF_PROBE is set alongside YMUX_CAPTURE_OUT; run it with
/// `scripts/perf-probe.sh`, which builds the `ymux-probe --perf-fixture` data.
///
/// It types into the goal's reply editor while driving every kind of agent
/// activity through the app's real entry points, and reports main-thread latency
/// per keystroke (enqueue to run). Afterwards it checks consistency: the rendered
/// discussion against the model, the editor against the saved draft, and the
/// saved store against memory.
@MainActor enum PerfProbe {
    static var enabled: Bool { ProcessInfo.processInfo.environment["YMUX_PERF_PROBE"] != nil }

    static func run(model: Coordinator, open: (String) -> Void) async {
        guard let out = CaptureHarness.out else { return }
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let env = ProcessInfo.processInfo.environment
        let seconds = Double(env["YMUX_PERF_PROBE"] ?? "") ?? 8
        var report: [String] = []
        func log(_ line: String) {
            report.append(line); NSLog("PERFPROBE " + line)
            try? report.joined(separator: "\n").write(to: out.appendingPathComponent("perf.txt"), atomically: true, encoding: .utf8)
        }
        func finish() {
            try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
        }
        defer { finish() }
        NSApp.windows.first { $0.frame.width > 600 }?.setContentSize(NSSize(width: 1440, height: 900))
        let switchesWithKeys = env["YMUX_PERF_SWITCH"] != nil
        if !switchesWithKeys, let rounds = env["YMUX_PERF_GOALSWITCH"].flatMap(Int.init) {
            await goalSwitching(model: model, rounds: rounds, log: log); return
        }
        // The stall probe (#485) never takes the keyboard, so it runs behind other apps.
        if let stallSeconds = env["YMUX_PERF_STALLS"].flatMap(Double.init) {
            await stalls(model: model, seconds: stallSeconds, open: open, log: log); return
        }
        // These two modes send events through AppKit's key window. Keep their
        // timings comparable by skipping them when the harness stays behind.
        guard WindowPresentation.automatic.allowsKeyWindow() else {
            log("SKIP keyboard probe requires a key window (YMUX_STAY_BEHIND=1)"); return
        }
        if switchesWithKeys { await switching(model: model, open: open, log: log); return }
        guard let goal = (model.state.goals ?? []).max(by: { ($0.ledgerEntries?.count ?? 0) < ($1.ledgerEntries?.count ?? 0) }) else { log("FAIL no goal"); return }
        open(goal.id)
        // Workers on the large goal run turns for the whole probe.
        let workers = model.state.sessions.filter { $0.goalID == goal.id && !$0.manager }.map(\.id)
        for (n, id) in workers.enumerated() {
            guard let i = model.state.sessions.firstIndex(where: { $0.id == id }) else { continue }
            model.state.sessions[i].activeTurn = "perf-turn-\(n)"; model.state.sessions[i].activity = "Running"
        }
        let threads = workers.compactMap { id in model.state.sessions.first { $0.id == id }?.threadID }
        log("fixture goal=\(goal.title) entries=\(goal.ledgerEntries?.count ?? 0) workers=\(workers.count) goals=\(model.state.goals?.count ?? 0) sessions=\(model.state.sessions.count)")
        // YMUX_PERF_SUBSCRIBER=1: a host API client (docs/host-api.md) stays subscribed for the
        // whole probe, in process over a MemoryPipe, applying every event and watching this goal.
        var host: (service: HostService, client: HostClient, pipe: MemoryPipe?)?
        var stopPhone: (@MainActor () -> Void)?
        // YMUX_PERF_PHONE=1: the same, but through phone access: the real WebSocket listener on
        // loopback and a WebSocket client, as the iPhone app connects (not in a build without it, #310).
        if env["YMUX_PERF_PHONE"] != nil {
            do {
                let phone = try await AppExtensions.current.probeConnection(model)
                stopPhone = phone.stop
                let client = HostClient(); try await client.connect(phone.connection); try await client.watch(goal.id)
                host = (phone.service, client, nil); log("phone client connected over WebSocket")
            } catch { log("FAIL phone client: \(error)") }
        }
        // YMUX_PERF_REMOTE=1: a remote host is attached for the whole probe (step 6b): a second
        // coordinator the size of the owner's workspace (its own IDs), served over a MemoryPipe as ymuxd serves SSH,
        // shown in the sidebar, and changing all the time (a post every half second, an
        // agent's activity flipping every quarter), so its events stream throughout.
        var remote: (c: Coordinator, host: RemoteHost, goal: String, session: String)?
        // With YMUX_PERF_YMUXD (a macOS ymuxd), the remote host is a real ymuxd process,
        // reached through `ymuxd connect` as the app reaches a server, so the server's own
        // work (its store, its host feed) isn't on this app's main thread.
        var server: (host: RemoteHost, ymuxd: String, data: String)?
        if env["YMUX_PERF_REMOTE"] != nil, let ymuxd = env["YMUX_PERF_YMUXD"] {
            let data = "/tmp/ymux-pr-" + UUID().uuidString.prefix(8)
            let terminal = env["YMUX_PERF_TERMINAL"] == "remote" ? "YMUXD_PERF_TERMINAL=" + CodexHost.quote(PerfProbe.terminalScript) + " " : ""
            let command = "YMUXD_DATA=\(data) YMUXD_PERF_FIXTURE=3000,20,140 YMUXD_PERF_STREAM=1 \(terminal)\(CodexHost.quote(ymuxd)) connect"
            let host = RemoteHosts.shared.attach(RemoteHostConfig(id: "perf-remote", name: "Perf remote", command: command), connector: RemoteHost.processConnector())
            for _ in 0..<600 where host.link != .connected || (host.view.state.goals ?? []).count < 100 { try? await Task.sleep(for: .milliseconds(100)) }
            server = (host, ymuxd, data)
            log("remote ymuxd attached: goals=\(host.view.state.goals?.count ?? 0) sessions=\(host.view.state.sessions.count) link=\(host.link)")
        } else if env["YMUX_PERF_REMOTE"] != nil {
            do {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-perf-remote-\(UUID().uuidString)")
                let remoteProject = root.appendingPathComponent("projects/remote")
                try FileManager.default.createDirectory(at: remoteProject, withIntermediateDirectories: true)
                let c = try Coordinator(directory: root.appendingPathComponent("data"))
                c.state.settings.projectRoot = remoteProject.deletingLastPathComponent().path
                c.state.settings.executable = root.appendingPathComponent("offline").path
                c.discoverProjects()
                _ = try PerfFixture.populate(c, project: remoteProject, entries: 3000, agents: 20, goals: 140)
                let service = HostService(model: c, hostName: "perf-remote", ymuxVersion: "probe")
                let config = RemoteHostConfig(id: "perf-remote", name: "Perf remote", command: "perf")
                let host = RemoteHosts.shared.attach(config, connector: { _ in
                    MainActor.assumeIsolated {
                        let pipe = MemoryPipe(); service.serve(pipe.host, caller: .human(via: "perf-probe"))
                        return RemoteLink(connection: pipe.client, stop: { pipe.client.close() })
                    }
                })
                for _ in 0..<200 where host.link != .connected || (host.view.state.goals ?? []).isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
                let busy = (c.state.goals ?? []).max { ($0.ledgerEntries?.count ?? 0) < ($1.ledgerEntries?.count ?? 0) }
                if let busy, let session = c.state.sessions.first(where: { $0.goalID == busy.id }) ?? c.state.sessions.first {
                    remote = (c, host, busy.id, session.id)
                    log("remote host attached: goals=\(host.view.state.goals?.count ?? 0) sessions=\(host.view.state.sessions.count) link=\(host.link)")
                } else { log("FAIL remote host: nothing to stream") }
            } catch { log("FAIL remote host: \(error)") }
        }
        if env["YMUX_PERF_SUBSCRIBER"] != nil {
            let service = HostService(model: model, hostName: "perf-probe", ymuxVersion: "probe"), pipe = MemoryPipe(), client = HostClient()
            service.serve(pipe.host, caller: .human(via: "perf-probe"))
            do { try await client.connect(pipe.client); try await client.watch(goal.id); host = (service, client, pipe); log("subscriber connected") }
            catch { log("FAIL subscriber: \(error)") }
        }
        // YMUX_PERF_TERMINAL=local|remote: a terminal streams output in a window of its own
        // while the probe types into the goal's reply box, from a local process or from
        // the real ymuxd's agent through a remote terminal (the 6c perf gate).
        var streaming: (view: EmbeddedTerminalView, window: NSWindow, remote: RemoteTerminal?)?
        if let mode = env["YMUX_PERF_TERMINAL"] {
            do {
                var remoteTerminal: RemoteTerminal?
                let view: EmbeddedTerminalView
                if mode == "remote" {
                    guard let server, let session = server.host.view.state.sessions.first(where: { $0.title == "Perf terminal" }) else { throw YmuxError.message("no remote perf terminal (YMUX_PERF_REMOTE and YMUX_PERF_YMUXD are needed)") }
                    let terminal = try RemoteTerminal(host: server.host, session: session)
                    remoteTerminal = terminal; view = terminal.view
                } else {
                    view = try EmbeddedTerminalView(command: "/bin/sh -c " + CodexHost.quote(PerfProbe.terminalScript), cwd: NSHomeDirectory(), provider: .claude)
                }
                let window = AuxiliaryWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                if let s = (NSScreen.main)?.visibleFrame { window.setFrameOrigin(NSPoint(x: s.maxX - 24, y: s.minY - window.frame.height + 24)) }
                window.orderFrontRegardless()
                streaming = (view, window, remoteTerminal)
                var shown = false
                for _ in 0..<200 where !shown { try? await Task.sleep(for: .milliseconds(50)); shown = view.screenText().contains("streaming output line") }
                log((shown ? "PASS" : "FAIL") + " \(mode) terminal streams output")
            } catch { log("FAIL \(mode) terminal: \(error.localizedDescription)") }
        }
        func streamedLine() -> Int? {
            guard let text = streaming?.view.screenText() else { return nil }
            return text.split(separator: "\n").compactMap { line -> Int? in
                guard let r = line.range(of: " streaming output line") else { return nil }
                return Int(line[..<r.lowerBound].trimmingCharacters(in: .whitespaces).suffix(6))
            }.max()
        }
        let streamStart = (streamedLine(), Date())
        defer {
            if let streaming {
                if let first = streamStart.0, let last = streamedLine() {
                    log(String(format: "terminal streamed %d lines in %.0f s (%.0f a second)", last - first, Date().timeIntervalSince(streamStart.1), Double(last - first) / Date().timeIntervalSince(streamStart.1)))
                }
                streaming.remote?.close(); streaming.view.close(); streaming.window.orderOut(nil)
            }
        }
        await CaptureHarness.wait(4)

        func views(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap(views) }
        let window = NSApp.windows.first { $0.frame.width > 600 }
        let all = window?.contentView.map(views) ?? []
        guard let editor = all.compactMap({ $0 as? NSTextView }).filter(\.isEditable).first(where: { $0.string.contains("REPLY_DRAFT") }) else { log("FAIL no reply editor"); return }
        window?.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        let web = all.compactMap { $0 as? WKWebView }.filter { !$0.isHiddenOrHasHiddenAncestor }.max { $0.bounds.height < $1.bounds.height }

        final class Box: @unchecked Sendable { var latency: [Double] = []; var stop = false; var typed = 0; var posted = 0; var slow: [(at: Double, ms: Double)] = [] }
        // Each run-loop pass of the main thread (waking to going back to wait): its wall time
        // and the main thread's CPU time, so a slow keystroke can be told apart: the main
        // thread busy with work (CPU close to wall), or the process not running (wall ≫ CPU,
        // or the main thread idle meanwhile).
        let passes = MainThreadPasses(); passes.start()
        defer { passes.stop() }
        var posted = 0
        // Types like a person: real key-down events through the app's event queue,
        // so the keystroke waits behind whatever the main thread is doing and the
        // app sees typing as typing. Latency is from posting to handling.
        guard let windowNumber = window?.windowNumber else { log("FAIL no window"); return }
        NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil); window?.makeFirstResponder(editor)
        var typingBox: Box?
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.characters == "x", event.modifierFlags.intersection([.command, .control]).isEmpty, let box = typingBox {
                let now = ProcessInfo.processInfo.systemUptime, ms = (now - event.timestamp) * 1000
                box.latency.append(ms); box.typed += 1
                if ms > 50 { box.slow.append((event.timestamp, ms)) }
            }
            return event
        }
        defer { monitor.map(NSEvent.removeMonitor) }
        func phase(_ name: String, stream: Bool = false, lifecycle: Bool = false, discussion: Bool = false, reconcile: Bool = false) async {
            let box = Box(); typingBox = box
            let before = (editor.string as NSString).length
            let typing = Thread {
                while !box.stop {
                    if let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7) {
                        NSApp.postEvent(key, atStart: false); box.posted += 1
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            typing.start()
            // A known long pass, to check the sampler: 200 ms of CPU, then 200 ms asleep.
            if env["YMUX_PERF_SAMPLER_SELFTEST"] != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { samplerSelfTest() } }
            let start = Date()
            var token = 0, lastLife = start, lastPost = start, lastReconcile = start
            while Date().timeIntervalSince(start) < seconds {
                if stream {
                    for thread in threads { model.client.onNotification?("item/agentMessage/delta", ["threadId": thread, "delta": "token\(token) "]); token += 1 }
                }
                if lifecycle, Date().timeIntervalSince(lastLife) >= 2 {
                    lastLife = Date()
                    for thread in threads {
                        model.client.onNotification?("thread/status/changed", ["threadId": thread, "status": ["type": "active"]])
                        // Like the RPC client, handle each request in its own task.
                        Task { await model.client.onRequest?("perf-" + UUID().uuidString, "item/tool/call", ["threadId": thread, "callId": UUID().uuidString, "tool": "ymux_read_inbox", "arguments": [:] as Object]) }
                    }
                }
                if discussion, Date().timeIntervalSince(lastPost) >= 1, let current = model.state.goals?.first(where: { $0.id == goal.id }) {
                    lastPost = Date(); posted += 1
                    do { _ = try model.updateGoal(managerID: current.managerID, args: ["goal_id": goal.id, "expected_revision": current.revision, "ledger_message": "Probe post \(posted): **progress** on `item-\(posted)`.\n\n- step one\n- step two"]) }
                    catch { log("post failed: \(error.localizedDescription)") }
                }
                if reconcile, Date().timeIntervalSince(lastReconcile) >= 3 {
                    lastReconcile = Date()
                    for _ in 0...workers.count { model.persistInBackground("perf.reconciled") }
                }
                try? await Task.sleep(for: .milliseconds(33))
            }
            box.stop = true
            // Wait until every posted keystroke has been handled before counting.
            for _ in 0..<100 where box.typed < box.posted { try? await Task.sleep(for: .milliseconds(50)) }
            try? await Task.sleep(for: .milliseconds(100))
            typingBox = nil
            // Every keystroke must reach the reply box, or the latency measured nothing real.
            let landed = (editor.string as NSString).length - before
            if landed != box.typed || box.typed == 0 { log("FAIL \(name): \(box.typed) keystrokes but \(landed) characters reached the reply box") }
            let q = box.latency.sorted()
            func pct(_ p: Double) -> Double { q.isEmpty ? 0 : q[min(q.count - 1, Int(Double(q.count) * p))] }
            let verdict = pct(0.99) < 16 && pct(1) < 50 ? "PASS" : "MISS"
            log(String(format: "%@ %@: keys=%d p50=%.1f p95=%.1f p99=%.1f max=%.1f ms over16=%d over50=%d", verdict, name, q.count, pct(0.5), pct(0.95), pct(0.99), pct(1), q.filter { $0 > 16 }.count, q.filter { $0 > 50 }.count))
            for hitch in box.slow.prefix(6) { log("HITCH \(name) " + passes.describe(from: hitch.at, to: hitch.at + hitch.ms / 1000, latency: hitch.ms)) }
            for long in passes.sampler.take() { log("LONGPASS \(name) " + long.report()) }
        }
        // Working dots pulse through Core Animation, not per-frame SwiftUI updates. The sidebar
        // has none since #249, so there may be no canvas or inspector dots on screen to check.
        let rings = (window?.contentView.map(views) ?? []).compactMap { $0 as? PulseRingView }
        let pulsing = rings.filter(\.isPulsing).count
        log(rings.isEmpty ? "SKIP no working dots on screen" : pulsing != rings.count ? "FAIL working dots: \(pulsing) of \(rings.count) pulsing" : "PASS working dots pulse in Core Animation (\(pulsing))")
        // The remote host changes on its own schedule, apart from the phases' loop (which is
        // the same with or without it): an agent's activity flips every quarter second, a post
        // every half. The stand-in server runs in this process, so its changes are made in
        // memory: a real ymuxd saves its store on the server, and that write (about 55 ms at
        // this size, synchronous) isn't the Mac's to measure.
        let remoteStream = remote.map { remote in Task { @MainActor in
            var n = 0
            while !Task.isCancelled {
                if let i = remote.c.state.sessions.firstIndex(where: { $0.id == remote.session }) {
                    remote.c.state.sessions[i].activity = remote.c.state.sessions[i].activity == "Running" ? "Idle" : "Running"
                }
                if n % 2 == 0, let g = remote.c.state.goals?.firstIndex(where: { $0.id == remote.goal }) {
                    var goal = remote.c.state.goals![g]
                    goal.ledgerEntries = (goal.ledgerEntries ?? []) + [GoalLedgerEntry(author: "Lead agent", authorID: goal.managerID, kind: "message", body: "Remote post \(n / 2)")]
                    goal.unseenUpdateAt = goal.unseenUpdateAt ?? Date(); goal.revision += 1; goal.updatedAt = Date()
                    remote.c.state.goals![g] = goal
                }
                n += 1
                try? await Task.sleep(for: .milliseconds(250))
            }
        } }
        // YMUX_PERF_IDLE_ROUNDS=n runs only idle phases, n of them, to catch rare main-thread
        // passes; the first is the same idle phase a normal run starts with.
        if let rounds = env["YMUX_PERF_IDLE_ROUNDS"].flatMap(Int.init), rounds > 0 {
            remoteStream?.cancel()
            // Minutes in the background would let App Nap throttle the app and the probe's
            // threads (keys posted slower, passes stretched); a user's open window has none.
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "perf probe idle rounds")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            // Each round starts from the same reply text: a thousand typed x's would make
            // every keystroke lay out and spell-check one huge word.
            let initial = editor.string
            for round in 1...rounds {
                if round > 1 { editor.string = initial; editor.setSelectedRange(NSRange(location: (initial as NSString).length, length: 0)) }
                await phase(round == 1 ? "idle" : "idle-\(round)")
            }
            log("idle rounds done: \(rounds) phases of \(Int(seconds)) s")
            return
        }
        await phase("idle")
        await phase("streaming", stream: true)
        await phase("lifecycle", lifecycle: true)
        await phase("discussion", discussion: true)
        await phase("all", stream: true, lifecycle: true, discussion: true, reconcile: true)
        remoteStream?.cancel()
        await CaptureHarness.wait(2)
        if let server {
            func stats(_ q: [Double]) -> String {
                let q = q.sorted().map { $0 * 1000 }
                func pct(_ p: Double) -> Double { q.isEmpty ? 0 : q[min(q.count - 1, Int(Double(q.count) * p))] }
                return String(format: "n=%d p50=%.2f p95=%.2f max=%.2f ms", q.count, pct(0.5), pct(0.95), pct(1))
            }
            // A goal not shown carries its newest 20 entries: the newest post's number says how many arrived.
            let newest = (server.host.view.state.goals ?? []).flatMap { $0.ledgerEntries ?? [] }.compactMap { $0.body.hasPrefix("Remote post ") ? Int($0.body.dropFirst(12)) : nil }.max() ?? 0
            log((newest > 50 && server.host.link == .connected ? "PASS" : "FAIL") + " remote ymuxd streamed: newest post \(newest), link \(server.host.link)")
            log("remote view build (off main) " + stats(server.host.buildDurations))
            log("remote view swap (main) " + stats(server.host.applyDurations))
            log("remote projection rebuild (main) " + stats(server.host.projection.rebuildDurations))
            server.host.stop()
            let stop = Process(); stop.executableURL = URL(fileURLWithPath: server.ymuxd); stop.arguments = ["stop"]
            stop.environment = ["YMUXD_DATA": server.data, "HOME": NSHomeDirectory()]
            try? stop.run(); stop.waitUntilExit()
            try? FileManager.default.removeItem(atPath: server.data)
        }
        if let remote {
            func stats(_ q: [Double]) -> String {
                let q = q.sorted().map { $0 * 1000 }
                func pct(_ p: Double) -> Double { q.isEmpty ? 0 : q[min(q.count - 1, Int(Double(q.count) * p))] }
                return String(format: "n=%d p50=%.2f p95=%.2f max=%.2f ms", q.count, pct(0.5), pct(0.95), pct(1))
            }
            let newest = remote.host.view.state.goals?.first { $0.id == remote.goal }?.ledgerEntries?.last?.body ?? "-"
            let sent = remote.c.state.goals?.first { $0.id == remote.goal }?.ledgerEntries?.last?.body ?? "-"
            log((newest == sent && newest.hasPrefix("Remote post") ? "PASS" : "FAIL") + " remote host kept up: newest \(newest) (host \(sent)), link \(remote.host.link)")
            log("remote view build (off main) " + stats(remote.host.buildDurations))
            log("remote view swap (main) " + stats(remote.host.applyDurations))
        }

        // Consistency: the page shows exactly the entries the model says are visible.
        let current = model.state.goals?.first { $0.id == goal.id }
        let discussion = GoalDiscussion(entries: model.goalLedger(goal.id), openActions: current?.humanActions ?? [])
        let expected = (discussion.leading + discussion.trailing).map { "entry-" + $0.id }
        if let web {
            let shown: [String] = await withCheckedContinuation { c in
                web.evaluateJavaScript("Array.from(document.querySelectorAll('[id^=\"entry-\"]')).map(e=>e.id)") { value, _ in c.resume(returning: value as? [String] ?? []) }
            }
            log((shown == expected ? "PASS" : "FAIL") + " discussion DOM matches model: shown=\(shown.count) expected=\(expected.count) posted=\(posted)")
            if shown != expected { log("  first difference at \(zip(shown, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(shown.count, expected.count))") }
        } else { log("FAIL no discussion web view") }
        // The sidebar's projection equals what the coordinator's own functions give.
        model.projection.applyIfStale()
        log((model.projection.matchesModel ? "PASS" : "FAIL") + " sidebar projection matches coordinator (\(model.projection.rebuilds) rebuilds)")
        // The subscriber's cache is what the host lists now, as it arrives over the wire.
        if let host {
            await CaptureHarness.wait(1); await host.service.flush(); await CaptureHarness.wait(0.5)
            let wire = try? HostJSON.decoder().decode(HostAPI.GoalsList.self, from: HostJSON.encoder().encode(host.service.goalsList()))
            let cached = await host.client.goals, revision = await host.client.revision, fetches = await host.client.fetches
            let entries = await host.client.discussions[goal.id]?.entries.count ?? 0
            let q = host.service.batchDurations.map { $0 * 1000 }.sorted()
            func pct(_ p: Double) -> Double { q.isEmpty ? 0 : q[min(q.count - 1, Int(Double(q.count) * p))] }
            let same = wire.map { cached == Dictionary(uniqueKeysWithValues: $0.goals.map { ($0.id, $0) }) } ?? false
            log((same ? "PASS" : "FAIL") + String(format: " host subscriber cache matches host: batches=%d events=%d fetches=%d watched entries=%d; batch main-actor p50=%.2f p95=%.2f max=%.2f ms",
                                                     q.count, revision, fetches, entries, pct(0.5), pct(0.95), pct(1)))
            host.pipe?.cut(); await host.client.disconnect(); stopPhone?()
        }
        // The editor's text is what the draft holds.
        let draft = model.goalLedgerDraft(goal.id).text
        log((draft == editor.string ? "PASS" : "FAIL") + " reply draft matches editor (\(editor.string.count) characters)")
        // Sending with ⌘↩ posts exactly the editor's text, clears the editor and the
        // saved draft, and the page shows the new reply without a reload.
        let sent = editor.string
        if let window, let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) {
            if !window.performKeyEquivalent(with: key) { window.sendEvent(key) }
        }
        await CaptureHarness.wait(2)
        let last = model.goalLedger(goal.id).last
        let delivered = last?.authorID == "human" && last?.body == sent
        log((delivered && editor.string.isEmpty && model.goalLedgerDraft(goal.id).text.isEmpty ? "PASS" : "FAIL") + " send posts the editor text and clears it (posted=\(delivered) editor=\(editor.string.count) draft=\(model.goalLedgerDraft(goal.id).text.count))")
        if let web, let last {
            let shown: [String] = await withCheckedContinuation { c in
                web.evaluateJavaScript("Array.from(document.querySelectorAll('[id^=\"entry-\"]')).map(e=>e.id)") { value, _ in c.resume(returning: value as? [String] ?? []) }
            }
            log((shown.last == "entry-" + last.id ? "PASS" : "FAIL") + " sent reply appears last on the page")
        }
        await CaptureHarness.shot("perf_goal")
        // What's on disk is what's in memory.
        do {
            try model.flushGoalLedgerDrafts()
            model.persistInBackground("perf.final"); model.flushSaves()
            let saved = try Store.readOnlySnapshot(model.directory.appendingPathComponent("ymux.sqlite"))
            let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
            func same<T: Encodable>(_ a: T, _ b: T) -> Bool { (try? encoder.encode(a)) == (try? encoder.encode(b)) }
            let ok = same(saved.goals, model.state.goals) && same(saved.sessions.map(\.id), model.state.sessions.map(\.id)) && (saved.goalLedgerDrafts?[goal.id]?.text ?? "") == model.goalLedgerDraft(goal.id).text
            log((ok ? "PASS" : "FAIL") + " saved store matches memory")
        } catch { log("FAIL reload: \(error.localizedDescription)") }
    }

    /// Sidebar arrow keys (#138): how long each ↓/↑ waits behind the main thread
    /// while stepping through goals, how soon the last goal's discussion shows
    /// after a burst, and how long a single step takes to show its goal.
    private static func switching(model: Coordinator, open: (String) -> Void, log: (String) -> Void) async {
        func views(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap(views) }
        let window = NSApp.windows.first { $0.frame.width > 600 }
        guard let window, let outline = window.contentView.map(views)?.compactMap({ $0 as? NSOutlineView }).first else { log("FAIL no sidebar"); return }
        let p = model.projection
        // The sidebar's first rows, as it orders them: top-level open goals by phase.
        let listed = p.order.compactMap { p.placements[$0] }.filter { $0.status != "done" && $0.viewStatus != "snoozed" }
        let ids = Set(listed.map(\.id))
        let roots = listed.filter { $0.parentID.map { !ids.contains($0) } ?? true }
        let goals = roots.filter { p.inGroup($0.id) } + [GoalPhase.needsYou, .working, .waiting, .idle].flatMap { phase in roots.filter { !p.inGroup($0.id) && $0.phase == phase } }
        guard let first = goals.first else { log("FAIL no goals"); return }
        log("fixture goals=\(model.state.goals?.count ?? 0) open=\(goals.count) sessions=\(model.state.sessions.count)")
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        open(first.id)
        await CaptureHarness.wait(3)
        window.makeFirstResponder(outline)
        /// Whether the discussion on screen is this goal's (its newest entry is in the page).
        func shows(_ id: String) async -> Bool {
            guard model.ui.selectedGoalID == id, let last = model.goalLedger(id).last else { return false }
            let webs = window.contentView.map(views)?.compactMap { $0 as? WKWebView }.filter { !$0.isHiddenOrHasHiddenAncestor } ?? []
            for web in webs {
                let found: Bool = await withCheckedContinuation { c in
                    web.evaluateJavaScript("!!document.getElementById('entry-\(last.id)')") { value, _ in c.resume(returning: value as? Bool ?? false) }
                }
                if found { return true }
            }
            return false
        }
        func waitShown(_ id: String) async -> Double {
            let start = ProcessInfo.processInfo.systemUptime
            for _ in 0..<500 { if await shows(id) { break }; try? await Task.sleep(for: .milliseconds(5)) }
            return (ProcessInfo.processInfo.systemUptime - start) * 1000
        }
        final class Box: @unchecked Sendable { var latency: [Double] = [] }
        let box = Box()
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if [125, 126].contains(event.keyCode) { box.latency.append((ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000) }
            return event
        }
        defer { monitor.map(NSEvent.removeMonitor) }
        func key(_ code: UInt16, repeating: Bool) {
            let character = String(UnicodeScalar(code == 125 ? NSDownArrowFunctionKey : NSUpArrowFunctionKey)!)
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: repeating, keyCode: code) {
                NSApp.postEvent(event, atStart: false)
            }
        }
        func pct(_ q: [Double], _ x: Double) -> Double { q.isEmpty ? 0 : q.sorted()[min(q.count - 1, Int(Double(q.count) * x))] }
        // Single steps: press once, wait for the goal to show.
        var single: [Double] = [], index = 0
        for _ in 0..<6 where index + 1 < goals.count {
            index += 1
            key(125, repeating: false)
            let ms = await waitShown(goals[index].id)
            if model.ui.selectedGoalID == goals[index].id { single.append(ms) } else { log("FAIL single step did not open \(goals[index].title)") }
            await CaptureHarness.wait(0.7)
        }
        log(String(format: "single step to goal shown: n=%d p50=%.0f max=%.0f ms", single.count, pct(single, 0.5), pct(single, 1)))
        // Held key: key repeat at 30 Hz down, then back up.
        for (code, name) in [(UInt16(125), "down"), (126, "up")] {
            box.latency = []
            let loadsBefore = model.ui.goalDiscussionRequest
            let count = code == 125 ? min(30, goals.count - 1 - index) : index
            index += code == 125 ? count : -count
            for n in 0..<count { key(code, repeating: n > 0); try? await Task.sleep(for: .milliseconds(33)) }
            let posted = ProcessInfo.processInfo.systemUptime
            for _ in 0..<200 where box.latency.count < count { try? await Task.sleep(for: .milliseconds(10)) }
            let handled = (ProcessInfo.processInfo.systemUptime - posted) * 1000
            let shown = await waitShown(goals[index].id) + handled
            let moved = model.ui.selectedGoalID == goals[index].id, loads = model.ui.goalDiscussionRequest - loadsBefore
            let q = box.latency
            let verdict = moved && pct(q, 0.95) < 50 ? "PASS" : "MISS"
            log(String(format: "%@ held %@ x%d: key wait p50=%.0f p95=%.0f max=%.0f ms; goals loaded %d; last goal shown %.0f ms after the last key", verdict, name, q.count, pct(q, 0.5), pct(q, 0.95), pct(q, 1), loads, shown))
            await CaptureHarness.wait(1)
        }
        // Opening a goal elsewhere (⌘P, history, a link) moves the sidebar's
        // selection too, so the next ↓ continues from that goal.
        if goals.count > 3 {
            open(goals[2].id); await CaptureHarness.wait(1)
            window.makeFirstResponder(outline)
            key(125, repeating: false); _ = await waitShown(goals[3].id)
            log((model.ui.selectedGoalID == goals[3].id ? "PASS" : "FAIL") + " ↓ after opening a goal elsewhere continues from it")
        }
        await CaptureHarness.shot("perf_switch")
    }
}

extension PerfProbe {
    /// Set by the workspace view: selects a goal in the sidebar, as a click does
    /// (the List's selection binding), so the switch takes the real path.
    static var sidebarSelect: ((String) -> Void)?

    /// Physical footprint (what Activity Monitor shows as Memory) of a process, in MB.
    static func footprint(_ pid: pid_t = getpid()) -> Double {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } }
        return result == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : -1
    }

    /// Goal switching (#268): selects goals in the sidebar one after another and times
    /// each switch from the click to the discussion painted, with the marks along the way
    /// (`PerfMarks`) and the main thread's busy time. The first visit of each goal is
    /// cold; later rounds revisit them (warm). `YMUX_PERF_GOALSWITCH_LOOP=<seconds>`
    /// then keeps switching every 400 ms, for an external `sample`.
    static func goalSwitching(model: Coordinator, rounds: Int, log: (String) -> Void) async {
        func views(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap(views) }
        let env = ProcessInfo.processInfo.environment
        guard let window = NSApp.windows.first(where: { $0.frame.width > 600 }), let select = sidebarSelect else { log("FAIL no window"); return }
        // WebKit needs an unoccluded window for paint timings. Keep the
        // owner's foreground windows above Dev when the harness stays behind.
        if WindowPresentation.staysBehind { window.orderBack(nil) }
        else { window.orderFrontRegardless() }
        let goals = model.state.goals ?? []
        let rich = goals.filter { $0.title.hasPrefix("Switch goal") }
        let padding = goals.filter { $0.title.hasPrefix("Padding goal") }.prefix(2)
        let large = goals.filter { ($0.ledgerEntries?.count ?? 0) > 5000 }.prefix(1)
        let order = Array(rich) + Array(padding) + Array(large)
        guard order.count > 1 else { log("FAIL fixture has no switch goals (ymux-probe --perf-fixture --switch-goals N)"); return }
        func kind(_ g: Goal) -> String { g.title.hasPrefix("Switch") ? "rich" : g.title.hasPrefix("Padding") ? "small" : "large" }
        log("fixture goals=\(goals.count) sessions=\(model.state.sessions.count) order=\(order.map { "\(kind($0)):\($0.ledgerEntries?.count ?? 0)" }.joined(separator: ","))")
        let passes = MainThreadPasses(); passes.start()
        defer { passes.stop() }
        await CaptureHarness.wait(3)
        log(String(format: "memory start app=%.0f MB", footprint()))
        PerfMarks.recording = true
        defer { PerfMarks.recording = false }
        var visited: Set<String> = [model.ui.selectedGoalID ?? ""]
        struct Row { var kind: String; var cold: Bool; var at: [String: Double]; var busy: Double; var cpu: Double; var longest: Double; var after: Double }
        var rows: [Row] = []
        var webPIDs: Set<pid_t> = []
        func visibleWeb() -> WKWebView? { window.contentView.map(views)?.compactMap { $0 as? WKWebView }.first { !$0.isHiddenOrHasHiddenAncestor && $0.alphaValue > 0 && $0.window != nil } }
        func switchTo(_ goal: Goal) async -> Row? {
            _ = PerfMarks.take()
            let t0 = ProcessInfo.processInfo.systemUptime
            PerfMarks.mark("click")
            select(goal.id)
            var scrolled = false
            for _ in 0..<1500 {
                // A two-step switch (#270) scrolls the spare view before the window switches.
                if PerfMarks.marks.contains(where: { $0.name == "web.scrolled" }), model.ui.selectedGoalID == goal.id { scrolled = true; break }
                try? await Task.sleep(for: .milliseconds(2))
            }
            guard scrolled, model.ui.selectedGoalID == goal.id else { log("FAIL switch to \(goal.title) did not show (marks: \(PerfMarks.marks.map(\.name).joined(separator: ",")); selected \(model.ui.selectedGoalID == goal.id))"); return nil }
            if let web = visibleWeb() {
                // Two animation frames after the scroll: the page has been painted. WebKit stops
                // animation frames in a covered window, so give up after a second.
                // (A task group would wait for the stuck script too; the first answer wins instead.)
                let painted: Bool = await withCheckedContinuation { c in
                    var done = false
                    func finish(_ value: Bool) { if !done { done = true; c.resume(returning: value) } }
                    web.callAsyncJavaScript("await new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(r))); return 1", in: nil, in: .defaultClient) { finish((try? $0.get()) != nil) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { finish(false) }
                }
                if !painted { log("NOTE no animation frame within 1 s (window covered?) occlusion=\(window.occlusionState.contains(.visible) ? "visible" : "hidden")") }
                if let pid = web.value(forKey: "_webProcessIdentifier") as? Int32 { webPIDs.insert(pid) }
            } else { try? await Task.sleep(for: .milliseconds(1)) }
            PerfMarks.mark("web.painted")
            let painted = ProcessInfo.processInfo.systemUptime
            await CaptureHarness.wait(0.6)
            let end = ProcessInfo.processInfo.systemUptime
            var at: [String: Double] = [:]
            for m in PerfMarks.take() where at[m.name] == nil { at[m.name] = (m.at - t0) * 1000 }
            // Shown: when the spare view was swapped in (#270), else when the page was placed.
            if let flipped = at["web.flipped"] { at["web.revealed"] = flipped }
            let during = passes.passes.filter { $0.end > t0 && $0.start < painted }
            let after = passes.passes.filter { $0.end > painted && $0.start < end }
            let busy = during.reduce(0.0) { $0 + min($1.end, painted) - max($1.start, t0) } * 1000
            let cpu = during.reduce(0.0) { $0 + $1.cpu } * 1000
            let longest = (during.map { $0.end - $0.start }.max() ?? 0) * 1000
            let afterBusy = after.reduce(0.0) { $0 + min($1.end, end) - max($1.start, painted) } * 1000
            let cold = visited.insert(goal.id).inserted
            for long in passes.sampler.take() { log("LONGPASS \(kind(goal)) \(cold ? "cold" : "warm") " + long.report()) }
            let row = Row(kind: kind(goal), cold: cold, at: at, busy: busy, cpu: cpu, longest: longest, after: afterBusy)
            let names = ["destination", "selected", "obsidian.begin", "obsidian.end", "page.body", "thread.begin", "thread.end", "web.make.begin", "web.make.end", "web.prepare", "web.load", "ensureLedger.begin", "ensureLedger.end", "web.finish", "web.scrolled", "web.images", "web.presented", "web.flipped", "web.revealed", "web.painted"]
            log("SWITCH \(row.kind) \(cold ? "cold" : "warm") entries=\(goal.ledgerEntries?.count ?? 0) " + names.compactMap { n in at[n].map { String(format: "%@=%.1f", n, $0) } }.joined(separator: " ")
                + String(format: " | main busy=%.1f cpu=%.1f longest=%.1f after=%.1f ms", busy, cpu, longest, afterBusy))
            return row
        }
        for round in 0..<max(1, rounds) {
            for goal in order { if let row = await switchTo(goal) { rows.append(row) } }
            log(String(format: "memory after round %d app=%.0f MB web=%@", round, footprint(), webPIDs.map { String(format: "%d:%.0f MB", $0, footprint($0)) }.joined(separator: ",")))
        }
        func pct(_ q: [Double], _ x: Double) -> Double { q.isEmpty ? .nan : q.sorted()[min(q.count - 1, Int(Double(q.count) * x))] }
        for kind in ["rich", "small", "large"] {
            for cold in [true, false] {
                let group = rows.filter { $0.kind == kind && $0.cold == cold }
                guard !group.isEmpty else { continue }
                func span(_ a: String, _ b: String) -> [Double] { group.compactMap { r in r.at[b].flatMap { bv in r.at[a].map { bv - $0 } } } }
                func fmt(_ name: String, _ q: [Double]) -> String { String(format: "%@ p50=%.1f p90=%.1f max=%.1f", name, pct(q, 0.5), pct(q, 0.9), pct(q, 1)) }
                log("SUMMARY \(kind) \(cold ? "cold" : "warm") n=\(group.count): " + [
                    fmt("total(click→painted)", span("click", "web.painted")),
                    fmt("click→revealed", span("click", "web.revealed")),
                    fmt("click→destination", span("click", "destination")),
                    fmt("destination→page.body", span("destination", "page.body")),
                    fmt("thread html", span("thread.begin", "thread.end")),
                    fmt("WKWebView init", span("web.make.begin", "web.make.end")),
                    fmt("click→web.load", span("click", "web.load")),
                    fmt("web.load→finish", span("web.load", "web.finish")),
                    fmt("finish→scrolled", span("web.finish", "web.scrolled")),
                    fmt("scrolled→painted", span("web.scrolled", "web.painted")),
                    fmt("ensureLedger", span("ensureLedger.begin", "ensureLedger.end")),
                    fmt("obsidian.select", span("obsidian.begin", "obsidian.end")),
                    fmt("main busy", group.map(\.busy)), fmt("main cpu", group.map(\.cpu)), fmt("longest pass", group.map(\.longest)), fmt("busy in 600 ms after", group.map(\.after)),
                ].joined(separator: "; "))
            }
        }
        // YMUX_PERF_GOALSWITCH_FLASH=<n>: n slow switches for a screen recording; logs the window's
        // screen frame and each click's time (uptime), so frames can be matched to switches.
        if let n = env["YMUX_PERF_GOALSWITCH_FLASH"].flatMap(Int.init) {
            let f = window.frame, screen = window.screen?.frame ?? .zero
            log(String(format: "FLASH window x=%.0f y=%.0f w=%.0f h=%.0f (top-left origin y=%.0f) scale=%.0f", f.minX, f.minY, f.width, f.height, screen.maxY - f.maxY, window.backingScaleFactor))
            log("FLASH READY"); await CaptureHarness.wait(3)
            for k in 0..<n { log(String(format: "FLASH click %d at %.3f", k, ProcessInfo.processInfo.systemUptime)); select(order[k % order.count].id); await CaptureHarness.wait(1.5) }
            log("FLASH END")
        }
        if rich.count > 1 { await switchCarryOver(model: model, window: window, a: rich[0], b: rich[1], select: select, shown: { id in
            for _ in 0..<1500 { if PerfMarks.marks.contains(where: { $0.name == "web.scrolled" }), model.ui.selectedGoalID == id { try? await Task.sleep(for: .milliseconds(50)); return true }; try? await Task.sleep(for: .milliseconds(2)) }
            return false
        }, log: log) }
        if env["YMUX_PERF_GOALSWITCH_FEATURES"] != nil, rich.count > 3 { await switchFeatures(model: model, window: window, a: rich[2], b: rich[3], select: select, log: log) }
        if let seconds = env["YMUX_PERF_GOALSWITCH_LOOP"].flatMap(Double.init) {
            PerfMarks.recording = false
            log("LOOP START pid=\(getpid())")
            let end = ProcessInfo.processInfo.systemUptime + seconds
            var i = 0
            var next = ProcessInfo.processInfo.systemUptime + 30
            while ProcessInfo.processInfo.systemUptime < end {
                select(order[i % order.count].id); i += 1; try? await Task.sleep(for: .milliseconds(400))
                if let pid = visibleWeb()?.value(forKey: "_webProcessIdentifier") as? Int32 { webPIDs.insert(pid) }
                if ProcessInfo.processInfo.systemUptime > next {
                    next += 30
                    let live = webPIDs.map { footprint($0) }.filter { $0 >= 0 }
                    log(String(format: "LOOP memory after %d switches: app=%.0f MB web processes alive=%d total=%.0f MB", i, footprint(), live.count, live.reduce(0, +)))
                }
            }
            let live = webPIDs.map { footprint($0) }.filter { $0 >= 0 }
            log(String(format: "LOOP END switches=%d app=%.0f MB web processes alive=%d total=%.0f MB", i, footprint(), live.count, live.reduce(0, +)))
        }
    }
}

extension PerfProbe {
    /// The discussion's scroll-dependent features after a goal switch (#270): each prints a
    /// `CHECK` line of what it observed, to compare between builds (the in-place switch shows
    /// the page in a different web view than a load did).
    static func switchFeatures(model: Coordinator, window: NSWindow, a: Goal, b: Goal, select: (String) -> Void, log: (String) -> Void) async {
        func views(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap(views) }
        func all() -> [NSView] { window.contentView.map(views) ?? [] }
        func web() -> WKWebView? { all().compactMap { $0 as? WKWebView }.first { !$0.isHiddenOrHasHiddenAncestor && $0.alphaValue > 0 } }
        func js(_ script: String) async -> Any? {
            guard let web = web() else { return nil }
            return await withCheckedContinuation { c in web.evaluateJavaScript(script) { value, _ in c.resume(returning: value) } }
        }
        func shown(_ id: String) async -> Bool {
            for _ in 0..<300 { if model.ui.selectedGoalID == id, PerfMarks.marks.contains(where: { $0.name == "web.scrolled" }) { await CaptureHarness.wait(1); return true }; try? await Task.sleep(for: .milliseconds(10)) }
            return false
        }
        func open(_ goal: Goal) async -> Bool { _ = PerfMarks.take(); select(goal.id); return await shown(goal.id) }
        let views = { all().compactMap { $0 as? WKWebView } }
        let end = "window.innerHeight+window.scrollY>=document.documentElement.scrollHeight-2"
        let target = "(()=>{const t=document.querySelector('.target');if(!t)return 'none';const r=t.getBoundingClientRect();return t.id+(r.top>=-2&&r.top<window.innerHeight?' in view':' out of view')})()"
        // An earlier, hidden post on B asks for B's first action, so the Needs-you row reveals it.
        guard let bi = model.state.goals?.firstIndex(where: { $0.id == b.id }), let action = b.humanActions.first,
              let asked = model.state.goals?[bi].ledgerEntries?[100].id else { log("FAIL features: fixture"); return }
        model.state.goals?[bi].ledgerEntries?[100].actions = [action]
        PerfMarks.recording = true
        guard await open(a), await open(b) else { log("FAIL features: switch did not show"); return }
        log("CHECK switched: B shown, at end=\(await js(end) as? Bool ?? false), entries=\(await js("document.querySelectorAll('[id^=entry-]').length") as? Int ?? -1)")
        // ←/→ step through messages from the shown view.
        if let web = web() {
            window.makeFirstResponder(web)
            func arrow(_ code: UInt16) {
                let c = String(UnicodeScalar(code == 123 ? NSLeftArrowFunctionKey : NSRightArrowFunctionKey)!)
                if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code) { web.keyDown(with: e) }
            }
            arrow(123); await CaptureHarness.wait(0.4); let first = await js(target) as? String ?? "?"
            arrow(123); await CaptureHarness.wait(0.4); let second = await js(target) as? String ?? "?"
            arrow(124); await CaptureHarness.wait(0.4); let back = await js(target) as? String ?? "?"
            log("CHECK arrows: ← \(first); ← \(second); → \(back); first responder is the shown view=\(window.firstResponder === web)")
        }
        // Selection covers B's page only.
        _ = await js("getSelection().removeAllRanges();const r=document.createRange();r.selectNodeContents(document.body);getSelection().addRange(r)")
        let selected = await js("getSelection().toString()") as? String ?? ""
        log("CHECK selection: has B's text=\(selected.contains("Goal 3 in short")) has A's text=\(selected.contains("Goal 2 in short"))")
        _ = await js("getSelection().removeAllRanges()")
        // Find, with the match revealed.
        NotificationCenter.default.post(name: .discussionFind, object: DiscussionFindOperation.open); await CaptureHarness.wait(0.5)
        if let field = all().compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == "Find in discussion" }) {
            window.makeFirstResponder(field); (window.firstResponder as? NSTextView)?.insertText("Point 3 of goal", replacementRange: NSRange(location: 0, length: 0))
        }
        await CaptureHarness.wait(1.2)
        let current = "(()=>{const m=document.querySelector('mark.current');if(!m)return 'none';const r=m.getBoundingClientRect();return m.textContent+(r.top>=0&&r.bottom<=window.innerHeight?' in view':' out of view')})()"
        log("CHECK find: marks=\(await js("document.querySelectorAll('mark').length") as? Int ?? -1) current=\(await js(current) as? String ?? "?")")
        // Escape, as typed: the event goes through the window to the search field.
        if let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) { window.sendEvent(escape) }
        await CaptureHarness.wait(0.6)
        log("CHECK find closed: marks=\(await js("document.querySelectorAll('mark').length") as? Int ?? -1) at end=\(await js(end) as? Bool ?? false)")
        // Show earlier: the post that followed the gap stays where it was.
        _ = await js("window.scrollTo(0,0)"); await CaptureHarness.wait(0.4)
        let after = await js("(()=>{const g=document.getElementById('gap');const n=g&&g.nextElementSibling;return n?n.id+' '+Math.round(n.getBoundingClientRect().top):'none'})()") as? String ?? "?"
        _ = await js("document.querySelector('#gap a').click()"); await CaptureHarness.wait(1)
        let moved = after.split(separator: " ").first.map { "(()=>{const n=document.getElementById('\($0)');return n?Math.round(n.getBoundingClientRect().top):-1})()" } ?? "-1"
        log("CHECK show earlier: entries=\(await js("document.querySelectorAll('[id^=entry-]').length") as? Int ?? -1) post after gap before=\(after) after=\(await js(moved) as? Int ?? -9)")
        // A Needs-you row shows where it was asked, expanding the discussion when it's hidden.
        var pressed = false
        func walk(_ node: AnyObject, _ depth: Int) {
            guard !pressed, depth < 60, !(node is WKWebView) else { return }
            if let label = node.accessibilityLabel?() ?? nil, label.contains(action) {
                // The row is a tap target (onTapGesture), not an AX press: click its middle.
                if node.accessibilityRole?() == .button, let frame = node.accessibilityFrame?(), frame.width > 1 {
                    let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
                    func mouse(_ type: NSEvent.EventType) -> NSEvent? { NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) }
                    if let up = mouse(.leftMouseUp), let down = mouse(.leftMouseDown) { NSApp.postEvent(up, atStart: false); window.sendEvent(down); pressed = true; return }
                }
            }
            let children = (node as? NSObject)?.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)) == true ? (node.accessibilityChildren?() ?? nil) ?? [] : []
            for child in children { walk(child as AnyObject, depth + 1) }
        }
        if let root = window.contentView { walk(root, 0) }
        await CaptureHarness.wait(1.2)
        log("CHECK needs-you reveal: pressed=\(pressed) target=\(await js(target) as? String ?? "?") expected=entry-\(asked)")
        // New posts: yours is shown; an agent's keeps the reader's place.
        try? model.postGoalLedgerReply(b.id, text: "Feature check reply"); await CaptureHarness.wait(1)
        log("CHECK your post: at end=\(await js(end) as? Bool ?? false) last=\(await js("[...document.querySelectorAll('[id^=entry-]')].pop().textContent.includes('Feature check reply')") as? Bool ?? false)")
        _ = await js("window.scrollTo(0,300)"); await CaptureHarness.wait(0.4)
        if let i = model.state.goals?.firstIndex(where: { $0.id == b.id }), var goal = model.state.goals?[i] {
            goal.ledgerEntries = (goal.ledgerEntries ?? []) + [GoalLedgerEntry(author: "Lead agent", authorID: goal.managerID, kind: "message", body: "Feature check agent post")]
            model.state.goals?[i] = goal
        }
        await CaptureHarness.wait(1)
        log("CHECK agent post: scrollY=\(await js("Math.round(window.scrollY)") as? Int ?? -1) shown=\(await js("document.body.textContent.includes('Feature check agent post')") as? Bool ?? false)")
        // After an appearance change (a new head), switches still go through the spare.
        let size = model.state.settings.discussionFontSize
        model.state.settings.discussionFontSize = model.state.settings.discussionTextSize + 1; await CaptureHarness.wait(2)
        let switched = await open(a)
        log("CHECK after text size change: A shown=\(switched) at end=\(await js(end) as? Bool ?? false) in place=\(PerfMarks.marks.contains { $0.name == "web.flipped" })")
        model.state.settings.discussionFontSize = size; await CaptureHarness.wait(1.5)
        // The spare view, when there is one, is out of reach.
        let hidden = views().filter { $0.isHiddenOrHasHiddenAncestor || $0.alphaValue == 0 }
        log("CHECK spare: web views=\(views().count) hidden=\(hidden.count) takes focus=\(hidden.contains { window.makeFirstResponder($0); return window.firstResponder === $0 }) accessible=\(hidden.contains { !$0.isAccessibilityHidden() && !$0.isHidden }) stack children=\((web()?.superview?.accessibilityChildren() ?? []).count)")
        PerfMarks.recording = false
    }
}

extension PerfProbe {
    /// What a goal leaves behind when you switch away (#268): A gets a draft, earlier messages
    /// shown, an open search and an action being edited; then B must show none of them, and
    /// coming back to A must show only its saved draft, as when each goal had a page of its own.
    /// Prints a PASS or FAIL line per check; run it on an older build to compare.
    static func switchCarryOver(model: Coordinator, window: NSWindow, a: Goal, b: Goal, select: (String) -> Void, shown: (String) async -> Bool, log: (String) -> Void) async {
        func views(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap(views) }
        func all() -> [NSView] { window.contentView.map(views) ?? [] }
        func web() -> WKWebView? { all().compactMap { $0 as? WKWebView }.first { !$0.isHiddenOrHasHiddenAncestor && $0.alphaValue > 0 } }
        func composer() -> NSTextView? { all().compactMap { $0 as? NSTextView }.first { $0.isEditable && $0.accessibilityLabel() == "Reply to the discussion" && !$0.isHiddenOrHasHiddenAncestor } }
        func findField() -> NSTextField? { all().compactMap { $0 as? NSTextField }.first { $0.placeholderString == "Find in discussion" && !$0.isHiddenOrHasHiddenAncestor } }
        func js(_ script: String) async -> Any? {
            guard let web = web() else { return nil }
            return await withCheckedContinuation { c in web.evaluateJavaScript(script) { value, _ in c.resume(returning: value) } }
        }
        /// SwiftUI buttons by accessibility label (they aren't NSButtons).
        func press(_ label: String) -> Bool {
            var seen = Set<ObjectIdentifier>()
            func walk(_ node: AnyObject, _ depth: Int) -> Bool {
                guard depth < 60, seen.insert(ObjectIdentifier(node)).inserted else { return false }
                if node is WKWebView { return false }
                if (node.accessibilityLabel?() ?? nil) == label, node.accessibilityRole?() == .button { return node.accessibilityPerformPress?() ?? false }
                let children = (node as? NSObject)?.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)) == true ? (node.accessibilityChildren?() ?? nil) ?? [] : []
                return children.contains { walk($0 as AnyObject, depth + 1) }
            }
            return window.contentView.map { walk($0, 0) } ?? false
        }
        func editing() -> Bool { all().compactMap { $0 as? NSTextField }.contains { $0.isEditable && ($0.accessibilityLabel() == "Edit action" || $0.placeholderString == "Action") && !$0.isHiddenOrHasHiddenAncestor } }
        func check(_ ok: Bool, _ what: String) { log((ok ? "PASS " : "FAIL ") + "switch carry-over: " + what) }
        func state() async -> (draft: String?, entries: Int, find: Bool, edit: Bool, bottom: Bool, target: Bool) {
            let entries = await js("document.querySelectorAll('[id^=entry-]').length") as? Int ?? -1
            let bottom = await js("window.innerHeight+window.scrollY>=document.body.scrollHeight-100") as? Bool ?? false
            let target = await js("document.querySelectorAll('.target').length") as? Int ?? 0
            return (composer()?.string, entries, findField() != nil, editing(), bottom, target > 0)
        }
        PerfMarks.recording = true
        _ = PerfMarks.take(); select(a.id)
        guard await shown(a.id) else { log("FAIL switch carry-over: A did not show"); return }
        await CaptureHarness.wait(1)
        let fresh = await state()
        // A: type a draft, show earlier messages, open a search, start editing an action.
        if let editor = composer() { window.makeFirstResponder(editor); editor.insertText("DRAFT-A-268", replacementRange: editor.selectedRange()) }
        _ = await js("document.querySelector('#gap a').click()"); await CaptureHarness.wait(1)
        // ←/→ highlight a message (a ←/→ or Return step on the old page must not carry over).
        _ = await js(DiscussionPatch.stepScript(-1))
        NotificationCenter.default.post(name: .discussionFind, object: DiscussionFindOperation.open); await CaptureHarness.wait(0.5)
        if let field = findField() { window.makeFirstResponder(field); (window.firstResponder as? NSTextView)?.insertText("Report", replacementRange: NSRange(location: 0, length: 0)) }
        await CaptureHarness.wait(1)
        let pressed = press("Edit action"); await CaptureHarness.wait(0.5)
        let dirty = await state()
        log("carry-over A fresh: \(fresh)  A changed: \(dirty) pressed edit=\(pressed)")
        check(dirty.draft == "DRAFT-A-268" && dirty.entries > fresh.entries && dirty.find && dirty.edit, "set up on A (draft, earlier messages, search, action edit)")
        await CaptureHarness.shot("carryover_a")
        _ = PerfMarks.take(); select(b.id)
        guard await shown(b.id) else { log("FAIL switch carry-over: B did not show"); return }
        await CaptureHarness.wait(1)
        let onB = await state()
        log("carry-over B: \(onB)")
        check(onB.draft == "", "B's reply box is empty (no draft from A)")
        check(model.goalLedgerDraft(b.id).text.isEmpty && model.goalLedgerDraft(a.id).text == "DRAFT-A-268", "drafts saved per goal")
        check(onB.entries == fresh.entries, "B shows its latest messages only (A's Show earlier didn't carry over)")
        check(!onB.find, "no search bar on B")
        check(!onB.edit, "no action being edited on B")
        check(onB.bottom && !onB.target, "B opens at the bottom with nothing highlighted")
        await CaptureHarness.shot("carryover_b")
        _ = PerfMarks.take(); select(a.id)
        guard await shown(a.id) else { log("FAIL switch carry-over: A did not show again"); return }
        await CaptureHarness.wait(1)
        let back = await state()
        log("carry-over A again: \(back)")
        check(back.draft == "DRAFT-A-268", "A's draft is back")
        check(back.entries == fresh.entries && !back.find && !back.edit && back.bottom && !back.target, "A starts over otherwise (latest messages, no search, no edit, at the bottom)")
        await CaptureHarness.shot("carryover_a_again")
        if let editor = composer() { editor.selectAll(nil); editor.insertText("", replacementRange: editor.selectedRange()) }
        PerfMarks.recording = false
    }
}

extension PerfProbe {
    /// About 200 colored lines a second, as a busy agent's terminal.
    static let terminalScript = "i=0; while :; do printf '\\033[32m%06d\\033[0m streaming output line with some text to fill the row, like an agent at work\\n' $i; i=$((i+1)); sleep 0.005; done"
}

@inline(never) func samplerSelfTest() {
    let end = ProcessInfo.processInfo.systemUptime + 0.2
    var x = 0.0
    while ProcessInfo.processInfo.systemUptime < end { x += sin(x) }
    if x == 42 { NSLog("") }
    usleep(200_000)
}

/// The main thread's run-loop passes (from waking to waiting again), for the perf probe's
/// slow keystrokes: what the main thread did while a key waited.
@MainActor final class MainThreadPasses {
    struct Pass { var start: Double; var end: Double; var cpu: Double }
    private(set) var passes: [Pass] = []
    private var current: (start: Double, cpu: Double)?
    private var observer: CFRunLoopObserver?
    /// Samples the main thread's stack during passes over 100 ms.
    let sampler = MainThreadSampler()
    static func cpu() -> Double { var t = timespec(); clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t); return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9 }
    func start() {
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime, cpu = Self.cpu()
                if activity == .afterWaiting { self.current = (now, cpu); self.sampler.began(now) }
                else if let current = self.current {
                    self.sampler.ended(now, cpu: cpu - current.cpu)
                    if now - current.start > 0.004 { self.passes.append(Pass(start: current.start, end: now, cpu: cpu - current.cpu)) }
                    self.current = nil
                    if self.passes.count > 20000 { self.passes.removeFirst(10000) }
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }
    func stop() { if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }; observer = nil; sampler.stop() }
    /// The passes over 4 ms that overlap a key's wait, and how much of the wait they cover.
    func describe(from: Double, to: Double, latency: Double) -> String {
        let overlapping = passes.filter { $0.end > from && $0.start < to }
        let busy = overlapping.reduce(0.0) { $0 + min($1.end, to) - max($1.start, from) } * 1000
        let cpu = overlapping.reduce(0.0) { $0 + $1.cpu } * 1000
        let longest = overlapping.max { ($0.end - $0.start) < ($1.end - $1.start) }
        return String(format: "latency=%.0f ms main busy=%.0f ms (%.0f%%) cpu=%.0f ms longest pass=%.0f ms (cpu %.0f) passes=%d",
                      latency, busy, latency > 0 ? busy / latency * 100 : 0, cpu, ((longest?.end ?? 0) - (longest?.start ?? 0)) * 1000, (longest?.cpu ?? 0) * 1000, overlapping.count)
    }
}
#endif
