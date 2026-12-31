import AppKit
import WebKit
import YmuxCore
import YmuxMac
import YmuxProtocol

#if DEBUG || YMUX_PROBE
/// Dev screenshots and checks of interactive apps on `ymux-probe --inline-apps-fixture` data:
/// `YMUX_CAPTURE_INLINE_APPS=panel` checks panel lifecycle, Reload and Send (#530).
/// `first` makes choices (clicks on the app, notes typed through
/// its page), shows the goal manager's, quick chat's, the sandbox check's and the remote goal's
/// apps; `reopen`, after a restart on the same data, checks the choices came back, sends them
/// and puts the goal manager's app's message in its reply box. Writes `inline-apps.log`.
@MainActor enum InlineAppCapture {
    typealias H = CaptureHarness
    static func run(_ model: Coordinator, out: URL, collapse: () -> Void, escape: () -> Void, show: @escaping (Destination) -> Void) async {
        var log: [String] = []
        func step(_ text: String) { log.append(text); try? (log.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("inline-apps.log"), atomically: true, encoding: .utf8) }
        defer { try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8) }
        let window = NSApp.windows.first { $0.frame.width > 600 }
        window?.setContentSize(NSSize(width: 1440, height: 900))
        func goal(_ prefix: String) -> Goal? { model.view.state.goals?.first { $0.title.hasPrefix(prefix) } }
        guard let tidy = goal("Tidy up"), let sandbox = goal("Sandbox check") else { step("FAIL fixture goals missing"); return }
        let phase = ProcessInfo.processInfo.environment["YMUX_CAPTURE_INLINE_APPS"] ?? "first"
        step("phase \(phase)")
        if phase == "panel" {
            ThemeChange.choose(WorkspaceTheme.classic.id, model: model)
            show(.goal(tidy.id))
            await H.wait()
            collapse()
            await H.wait()
            await H.shot("01_button")
            guard let web = await running(in: window, .goal(tidy.id), step: step),
                  let panel = panelViews(in: window).first else { return }
            await H.wait()
            let controller = panel.controller
            step("attached=\(web.window === window), panel=\(panel.bounds), web=\(web.bounds)")
            await H.shot("02_panel")
            InlineAppController.captureAnswer = { alert in
                step("confirmation: \(alert.messageText) \(alert.informativeText)")
                return alert.messageText.hasPrefix("Reload") || alert.messageText.hasPrefix("Send this") ? .alertFirstButtonReturn : .cancel
            }
            defer { InlineAppController.captureAnswer = nil }
            _ = await js(web, "document.querySelector('button.archive').click(); ymux.onThemeChange(t => window.changed = t.dark); return 1")
            ThemeChange.choose(WorkspaceTheme.githubLight.id, model: model)
            await H.wait()
            step("theme dark=\(await js(web, "return String(window.changed)") ?? "missing"), state saved=\((try? await model.inlineAppState(controller.ref)) != nil)")
            await H.shot("03_light")
            controller.reload(in: window)
            await H.wait(2)
            guard let fresh = panelViews(in: window).first?.controller, let reloaded = fresh.app?.webView else { step("FAIL no reloaded app"); return }
            step("new snapshot=\(fresh.snapshot != controller.snapshot), state cleared=\((try? await model.inlineAppState(fresh.ref)) == nil), old stopped=\(controller.app == nil)")
            _ = await js(reloaded, "document.querySelector('button.archive').click(); document.querySelector('#send').click(); return 1")
            await H.wait()
            if let reply = model.goalLedger(tidy.id).last { step("send author=\(reply.authorID) result=\(reply.body.contains("ymux-app-result"))") }
            escape()
            await H.wait()
            step("escape: running=\(InlineAppRuntime.shared.count), detached=\(reloaded.window == nil)")
            await H.shot("04_agent")
            guard let reopened = await running(in: window, .goal(tidy.id), step: step) else { return }
            collapse()
            await H.wait()
            step("collapse: running=\(InlineAppRuntime.shared.count), detached=\(reopened.window == nil)")
            show(.manager)
            guard let manager = await running(in: window, .manager, step: step) else { return }
            show(.quickChat)
            guard let chat = await running(in: window, .quickChat, step: step) else { return }
            step("manager detached=\(manager.window == nil), quick chat attached=\(chat.window === window)")
            if let remote = RemoteHosts.shared.hosts.first, let goal = remote.view.state.goals?.first {
                show(.goal(goal.id))
                guard let remoteWeb = await running(in: window, .goal(goal.id), step: step) else { return }
                step("quick chat detached=\(chat.window == nil), remote attached=\(remoteWeb.window === window)")
            }
            return
        }
        if phase == "request" { return await requests(model, window: window, show: show, step: step) }

        show(.goal(tidy.id))
        guard let app = await running(in: window, .goal(tidy.id), step: step) else { return }
        await H.wait(1)
        if phase == "first" {
            await H.shot("01_goal_app")
            // Clicks on Archive for two projects, inside the inspector.
            for id in ["chess-openings", "coffee-log"] {
                let clicked = await click(app, selector: ".row[data-id='\(id)'] button.archive", in: window)
                step("click archive \(id): \(clicked)")
            }
            _ = await js(app, "document.querySelector(\".row[data-id='blog-drafts'] button.keep\").scrollIntoView({block:'center'}); return 1")
            await H.wait(0.3)
            step("click keep blog-drafts: \(await click(app, selector: ".row[data-id='blog-drafts'] button.keep", in: window))")
            for (id, note) in [("blog-drafts", "keep: I still post drafts from it"), ("xmux-old", "superseded by ymux")] {
                _ = await js(app, "const n = document.querySelector(\".row[data-id='\(id)'] .note\"); n.focus(); n.value = '\(note)'; n.dispatchEvent(new Event('input')); return 1")
            }
            await H.wait(1.5)
            await H.shot("02_choices")
            step("saved state on this Mac: " + ((try? await model.inlineAppState(ref(tidy.id, model))) ?? "nil").map { String($0) }.joined().prefix(400))
            show(.manager); _ = await running(in: window, .manager, step: step); await H.wait(1); await H.shot("04_manager")
            show(.quickChat); _ = await running(in: window, .quickChat, step: step); await H.wait(1); await H.shot("05_quick_chat")
            show(.goal(sandbox.id)); _ = await running(in: window, .goal(sandbox.id), step: step); await H.wait(5); await H.shot("06_sandbox")
            // The app clicked its link: ymux asks before opening it.
            step("link confirmation shown: \(window?.attachedSheet != nil)")
            await H.shot("06b_link_confirm", sheet: true)
            step("pressed Cancel: \(press("Cancel", in: window))")
            await H.wait(0.5)
            step("sandbox results: " + (((try? await model.inlineAppState(ref(sandbox.id, model))) ?? nil) ?? "nil"))
            // The remote goal: its snapshot and state come from its host.
            for _ in 0..<60 where !(RemoteHosts.shared.hosts.first.map { $0.isConnected && !($0.view.state.goals ?? []).isEmpty } ?? false) { await H.wait(1) }
            if let remote = RemoteHosts.shared.hosts.first, let remoteGoal = remote.view.state.goals?.first {
                step("remote host \(remote.config.name) supportsInlineApps=\(remote.supportsInlineApps)")
                show(.goal(remoteGoal.id))
                if let remoteApp = await running(in: window, .goal(remoteGoal.id), step: step) {
                    await H.wait(1)
                    step("remote click: \(await click(remoteApp, selector: ".row[data-id='zig-learn'] button.archive", in: window))")
                    await H.wait(1.5)
                    await H.shot("07_remote")
                    let entry = remote.view.goalLedger(remoteGoal.id).last { InlineApp.mayContainBlock($0.body) && $0.authorID != "human" }
                    if let entry {
                        let state = try? await remote.inlineAppState(InlineApp.Ref(surface: .goal(remoteGoal.id), entryID: entry.id, index: 0))
                        step("remote state from its host: " + String((state ?? nil)?.prefix(200) ?? "nil"))
                    }
                }
            } else { step("FAIL no remote goal") }
        } else {
            let restored = await js(app, "return [...document.querySelectorAll('.row')].filter(r => r.querySelector('button.archive').getAttribute('aria-pressed') === 'true' && ['chess-openings','coffee-log'].includes(r.dataset.id)).length + ' archived, note=' + document.querySelector(\".row[data-id='blog-drafts'] .note\").value")
            step("after restart: \(restored ?? "nil")")
            await H.shot("08_reopened")
            step("click send: \(await click(app, selector: "#send", in: window))")
            await H.wait(1.2)
            await H.shot("09_confirm_window")
            await H.shot("09_confirm", sheet: true)
            if let scroll = window?.attachedSheet?.contentView.map(descendants)?.compactMap({ $0 as? NSScrollView }).first {
                step("confirm preview: scrolled to y=\(scroll.contentView.bounds.origin.y) of \(scroll.documentView?.frame.height ?? 0), starts with: " + ((scroll.documentView as? NSTextView)?.string.prefix(40) ?? ""))
            }
            let pressed = press("Send", in: window)
            step("pressed Send: \(pressed)")
            await H.wait(2)
            if let sheet = window?.attachedSheet {
                step("FAIL a sheet is still open: " + (sheet.contentView.map(descendants)?.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " | ") ?? ""))
                await H.shot("10_error", sheet: true)
                _ = press("OK", in: window)
            }
            await H.shot("10_sent")
            if let reply = model.goalLedger(tidy.id).last {
                step("last entry author=\(reply.authorID) kind=\(reply.kind):\n" + reply.body.prefix(900))
            }
            let inbox = (model.state.supervisorUpdates ?? []).filter { $0.goalID == tidy.id }
            step("inbox for the goal's lead: " + inbox.map { "\($0.kind) userOrigin=\($0.isUserOrigin) result=\($0.detail.contains("ymux-app-result"))" }.joined(separator: "; "))
            // The goal manager's app: Put in Reply Box.
            show(.manager)
            if let managerApp = await running(in: window, .manager, step: step) {
                await H.wait(1)
                step("manager click send: \(await click(managerApp, selector: "#send", in: window))")
                await H.wait(1.2)
                step("pressed Put in Reply Box: \(press("Put in Reply Box", in: window))")
                await H.wait(1.5)
                await H.shot("11_manager_reply_box")
                if let id = model.view.topManager?.id {
                    step("manager draft: " + (UserDefaults.standard.string(forKey: managerDraftKey(id)) ?? "").prefix(160))
                    UserDefaults.standard.removeObject(forKey: managerDraftKey(id))
                }
            }
        }
    }

    /// `request` (#484): an app posted for a request answers it when the user sends from the app;
    /// an app without one (the goal "Old-style app") posts an ordinary reply and its goal's
    /// request stays. Clicks on the app's Send; the confirmation is answered in process
    /// (the window stays behind, which shows no sheet) and drawn to a file.
    static func requests(_ model: Coordinator, window: NSWindow?, show: @escaping (Destination) -> Void, step: @escaping (String) -> Void) async {
        guard let linked = model.view.state.goals?.first(where: { $0.title.hasPrefix("Plan the next") }),
              let old = model.view.state.goals?.first(where: { $0.title.hasPrefix("Old-style") }) else { step("FAIL fixture goals missing"); return }
        var question = ""
        InlineAppController.captureAnswer = { alert in
            question = alert.messageText + " | " + alert.informativeText
            alert.layout()
            if let view = alert.window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds), let out = H.out {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("confirm-\(question.contains("leaves your list") ? "linked" : "unlinked").png"))
            }
            return alert.messageText.hasPrefix("Send this") ? .alertFirstButtonReturn : .cancel
        }
        defer { InlineAppController.captureAnswer = nil }
        for (goal, name) in [(linked, "linked"), (old, "unlinked")] {
            show(.goal(goal.id))
            guard let app = await running(in: window, .goal(goal.id), step: step) else { continue }
            await H.wait(1)
            let entry = model.goalLedger(goal.id).last { $0.authorID != "human" && !InlineApp.snapshots(in: $0.body).isEmpty }
            step("\(name): block request=\(entry.flatMap { InlineApp.fences(in: $0.body).first?.block?.request } ?? "nil")")
            step("\(name): requests before=\(model.view.state.goals?.first { $0.id == goal.id }?.humanActions ?? [])")
            await H.shot("12_\(name)_before")
            step("\(name): click archive: \(await click(app, selector: ".row[data-id='chess-openings'] button.archive", in: window))")
            question = ""
            step("\(name): click send: \(await click(app, selector: "#send", in: window))")
            for _ in 0..<20 where question.isEmpty { await H.wait(0.2) }
            await H.wait(1.5)
            step("\(name): confirmation: \(question)")
            let after = model.view.state.goals?.first { $0.id == goal.id }
            step("\(name): requests after=\(after?.humanActions ?? [])")
            if let reply = model.goalLedger(goal.id).last { step("\(name): last entry kind=\(reply.kind) quoted=\(reply.quotedAction ?? "nil") result=\(reply.body.contains("```ymux-app-result"))") }
            let inbox = (model.state.supervisorUpdates ?? []).filter { $0.goalID == goal.id }.last
            step("\(name): lead inbox=\(inbox.map { "\($0.kind): " + $0.detail.prefix(260) } ?? "none")")
            await H.shot("13_\(name)_after")
        }
    }

    static func ref(_ goalID: String, _ model: Coordinator) -> InlineApp.Ref {
        let entry = model.goalLedger(goalID).last { $0.authorID != "human" && !InlineApp.snapshots(in: $0.body).isEmpty }
        return InlineApp.Ref(surface: .goal(goalID), entryID: entry?.id ?? "", index: 0)
    }
    static func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
    static func panelViews(in window: NSWindow?) -> [InlineAppPanelView] {
        window?.contentView.map(descendants)?.compactMap { $0 as? InlineAppPanelView }.filter { !$0.isHiddenOrHasHiddenAncestor } ?? []
    }
    static func ledgerView(in window: NSWindow?) -> ReadOnlyWebView? {
        window?.contentView.map(descendants)?.compactMap { $0 as? ReadOnlyWebView }.first { !$0.isSpare && !$0.isHiddenOrHasHiddenAncestor }
    }
    /// Opens the app through the discussion button, then waits for its web view.
    static func running(in window: NSWindow?, _ surface: InlineApp.Surface, step: (String) -> Void) async -> WKWebView? {
        var clicked = false
        for _ in 0..<40 {
            if !clicked, let ledger = ledgerView(in: window), let stack = ledger.superview as? LedgerStack,
               stack.hasApp(on: surface) {
                clicked = (try? await ledger.evaluateJavaScript("!!document.querySelector('button[data-app]') && (document.querySelector('button[data-app]').click(), true)")) as? Bool == true
            }
            if let panel = panelViews(in: window).first(where: { $0.controller.status == .running && $0.controller.ref.surface == surface }), let web = panel.controller.app?.webView {
                for _ in 0..<20 where web.isLoading { await H.wait(0.2) }
                step("opened \(surface) via discussion button=\(clicked), view=\(web.bounds)")
                return web
            }
            await H.wait(0.5)
        }
        step("FAIL no running app: " + panelViews(in: window).map { "\($0.controller.status)" }.joined(separator: ", "))
        return nil
    }
    static func js(_ web: WKWebView, _ body: String) async -> String? {
        (try? await web.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)).map { "\($0)" }
    }
    /// A click on the element `selector` finds: mouse down and up through the window (so the
    /// window's hit testing is what routes it), then, if WebKit didn't deliver it (a window in
    /// the background takes its first click to activate), the DOM's own click. Returns "real",
    /// "dom" or "missing".
    static func click(_ web: WKWebView, selector: String, in window: NSWindow?) async -> String {
        if WindowPresentation.staysBehind {
            return await js(web, "document.querySelector(\(String(decoding: try! JSONEncoder().encode(selector), as: UTF8.self))).click(); return 'dom'") ?? "missing"
        }
        guard let window, let rect = try? await web.callAsyncJavaScript("""
            const e = document.querySelector(sel); if (!e) return null; e.scrollIntoView({block: 'center'});
            window.__clicked = false; e.addEventListener('click', () => { window.__clicked = true; }, {once: true, capture: true});
            const r = e.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]
            """, arguments: ["sel": selector], in: nil, contentWorld: .page) as? [NSNumber], rect.count == 2 else { return "missing" }
        let local = NSPoint(x: rect[0].doubleValue, y: web.isFlipped ? rect[1].doubleValue : web.bounds.height - rect[1].doubleValue)
        let point = web.convert(local, to: nil)
        let routed = window.contentView.flatMap { $0.hitTest($0.convert(point, from: nil)) }.map { $0 === web || $0.isDescendant(of: web) } ?? false
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { continue }
            window.sendEvent(event)
            await H.wait(0.08)
        }
        await H.wait(0.3)
        if await js(web, "return window.__clicked === true") == "1" { return "real (hit test reaches the app: \(routed))" }
        _ = await js(web, "document.querySelector(\(String(data: try! JSONEncoder().encode(selector), encoding: .utf8)!)).click(); return 1")
        return "dom (hit test reaches the app: \(routed))"
    }
    /// Presses the button titled `title` on the window's sheet (the confirmation).
    static func press(_ title: String, in window: NSWindow?) -> Bool {
        guard let sheet = window?.attachedSheet, let button = sheet.contentView.map(descendants)?.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else { return false }
        button.performClick(nil)
        return true
    }
}
#endif
