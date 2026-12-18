import Foundation
import YmuxCore
import YmuxProtocol

extension Probe {
    /// `--inline-apps-fixture DIR --ymuxd PATH [--leak-port N]` (#356): Dev data for inline apps.
    /// This Mac has a goal whose lead posted the archive-review example (70 projects, keep or
    /// archive and a note each), a goal with a hostile "sandbox check" app that tries every way
    /// out (to `127.0.0.1:N`, a server the harness runs and counts), and the same example in
    /// the goal manager's and quick chat's discussions. The local `ymuxd` at PATH (data under
    /// DIR/coder) has a goal with the example too. No agent can start. Prints the Mac's data folder.
    @MainActor static func inlineAppsFixture() async throws {
        let args = CommandLine.arguments
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let dir = value("--inline-apps-fixture"), dir.hasPrefix("/private/tmp/"), let ymuxd = value("--ymuxd") else {
            print("FAIL --inline-apps-fixture DIR (under /private/tmp) --ymuxd PATH [--leak-port N]"); exit(2)
        }
        let root = URL(fileURLWithPath: dir), fm = FileManager.default
        let port = value("--leak-port").flatMap(Int.init) ?? 9
        // The apps, at real paths (no symbolic link: DIR is under /private/tmp).
        let apps = root.appendingPathComponent("apps")
        try fm.createDirectory(at: apps, withIntermediateDirectories: true)
        let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/examples/inline-app-archive-review.html")
        let review = apps.appendingPathComponent("archive-review.html")
        try fm.copyItem(at: example, to: review)
        let check = apps.appendingPathComponent("sandbox-check.html")
        try sandboxCheckApp(port: port).write(to: check, atomically: true, encoding: .utf8)
        func block(_ file: URL, title: String, height: Int, action: Int? = nil) -> String {
            "```ymux-app\n{\"path\":\"\(file.path)\",\"title\":\"\(title)\",\"height\":\(height)\(action.map { ",\"action\":\($0)" } ?? "")}\n```"
        }
        let post = """
        `ymux_list_projects` now returns about 60 KB, so I looked for projects to archive. These 70 have had no goal or edit for months, or only finished goals. I suggest archiving the first two groups.

        \(block(review, title: "Archive candidates", height: 520))

        Mark each one, add a note where you want, and press **Send choices**. Nothing is archived until I get your answer.
        """

        func coordinator(_ data: URL, projects: URL, project: String) throws -> (Coordinator, String) {
            let c = try Coordinator(directory: data)
            let folder = projects.appendingPathComponent(project)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try "# \(project)\n\nFixture project for inline apps (#356).\n".write(to: folder.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
            c.state.settings.projectRoot = projects.path
            c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
            c.state.settings.claudeExecutable = root.appendingPathComponent("no-claude-here").path
            c.discoverProjects()
            guard let id = c.projects.first?.id else { print("FAIL no project in \(projects.path)"); exit(1) }
            return (c, id)
        }
        func lead(_ c: Coordinator, project: String, title: String = "Lead") -> Session {
            var lead = Session(projectID: project, title: title, workspace: project, manager: true)
            lead.threadID = UUID().uuidString.lowercased(); lead.threadStartedAt = Date()
            c.state.sessions.append(lead)
            return lead
        }

        // This Mac.
        let (c, project) = try coordinator(root.appendingPathComponent("data"), projects: root.appendingPathComponent("projects"), project: "Catalog")
        let mac = lead(c, project: project)
        let tidy = try c.updateGoal(managerID: mac.id, args: ["title": "Tidy up the project catalog", "detail": "ymux_list_projects returns about 60 KB. Find projects to archive and ask me.", "project_ids": [project], "ledger_message": post])
        let sandbox = try c.updateGoal(managerID: mac.id, args: ["title": "Sandbox check", "detail": "An app that tries to reach the network, files and ymux.", "project_ids": [project],
                                                                "ledger_message": "This app tries every way out of its sandbox and lists what happened.\n\n" + block(check, title: "Sandbox check", height: 460)])
        // #484: an app posted for a request, which its Send answers, beside another request; and
        // an app without `action` whose goal's request stays when the app sends.
        let ask = "Choose what to archive in the app below"
        let linked = try c.updateGoal(managerID: mac.id, args: ["title": "Plan the next archive pass", "detail": "Ask me which projects to archive, in an app.", "project_ids": [project],
                                                               "ledger_message": "Before the next pass I need your choices.\n\n" + block(review, title: "Archive candidates", height: 520, action: 1),
                                                               "human_actions": ["Confirm the backup of the catalog finished", ask], "work_state": "human"])
        let old = try c.updateGoal(managerID: mac.id, args: ["title": "Old-style app", "detail": "The same app, posted without naming its request.", "project_ids": [project],
                                                            "ledger_message": "Choose what to archive.\n\n" + block(review, title: "Archive candidates", height: 520), "human_actions": [ask], "work_state": "human"])
        try c.acknowledgeInbox(mac.id, ids: (c.state.supervisorUpdates ?? []).map(\.id))
        // The lead stays, idle, so the user's replies (and an app's Send) reach its inbox; as a
        // goal's lead (coordinatorGoalID) it isn't taken for the goal manager.
        let leadIndex = c.state.sessions.firstIndex { $0.id == mac.id }!
        c.state.sessions[leadIndex].activity = "Idle"; c.state.sessions[leadIndex].coordinatorGoalID = tidy.id
        // The goal manager and quick chat, each with an answer that shows the app.
        var manager = Session(projectID: project, title: "Goal manager", workspace: root.appendingPathComponent("projects/Catalog").path, manager: true)
        manager.threadID = "fixture-manager"; manager.activity = "Idle"
        var chat = Session(projectID: project, title: "Quick chat", workspace: root.appendingPathComponent("projects/Catalog").path)
        chat.standalone = true; chat.quickChat = true; chat.threadID = "fixture-quick-chat"; chat.activity = "Idle"
        c.state.sessions += [manager, chat]
        c.state.settings.metaProject = project
        c.state.settings.quickChatProjectID = project
        // A stand-in Codex answers them, so the answers are saved as real final answers are.
        let short = "Here's the list as an app.\n\n" + block(review, title: "Archive candidates", height: 420)
        try await c.connectFixtureCodex(delay: 0.2) { text in text.contains("quick") ? short : post }
        func settled(_ id: String?) async throws { for _ in 0..<100 where c.state.sessions.first(where: { $0.id == id })?.activeTurn != nil { try await Task.sleep(nanoseconds: 50_000_000) } }
        _ = try await c.messageGoalManager("Which projects should I archive?")
        try await settled(c.topManager?.id)
        try await c.messageQuickChat("Show me the archive list in quick chat")
        try await settled(c.quickChat?.id)
        try await Task.sleep(nanoseconds: 300_000_000)
        print("APPS manager=\(c.managerDiscussion.contains { InlineApp.snapshots(in: $0.body).count == 1 }) quickChat=\(c.quickChatDiscussion.contains { InlineApp.snapshots(in: $0.body).count == 1 })")
        c.markManagerDiscussionSeen(); c.markQuickChatDiscussionSeen()
        c.state.settings.remoteHosts = [RemoteHostConfig(id: "coder-sim", name: "Coder sim",
            command: "YMUXD_DATA='\(root.path)/coder/ymuxd' YMUXD_HOST_NAME=coder-sim YMUX_MOVE_HOME='\(root.path)/coder' '\(ymuxd)' connect")]
        for g in c.state.goals!.indices { c.state.goals![g].unseenUpdateAt = nil }
        try c.persist("fixture.inline_apps")

        // The remote host, with the app saved there (its copy is in ymuxd's own folders).
        let (r, remoteProject) = try coordinator(root.appendingPathComponent("coder/ymuxd/state"), projects: root.appendingPathComponent("coder/ymuxd/projects"), project: "Server catalog")
        let host = lead(r, project: remoteProject)
        let remote = try r.updateGoal(managerID: host.id, args: ["title": "Archive old server projects", "detail": "The same review, on the remote host.", "project_ids": [remoteProject], "ledger_message": post])
        try r.acknowledgeInbox(host.id, ids: (r.state.supervisorUpdates ?? []).map(\.id))
        let hostIndex = r.state.sessions.firstIndex { $0.id == host.id }!
        r.state.sessions[hostIndex].activity = "Idle"; r.state.sessions[hostIndex].coordinatorGoalID = remote.id
        for g in r.state.goals!.indices { r.state.goals![g].unseenUpdateAt = nil }
        try r.persist("fixture.inline_apps")
        print("GOALS tidy=\(tidy.id) sandbox=\(sandbox.id) remote=\(remote.id) linked=\(linked.id) old=\(old.id)")
        print(root.appendingPathComponent("data").path)
    }

    /// An app that tries to leave its sandbox and shows, and saves as its state, what each try did.
    static func sandboxCheckApp(port: Int) -> String {
        let base = "http://127.0.0.1:\(port)"
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <link rel="stylesheet" href="\(base)/style.css"><link rel="prefetch" href="\(base)/prefetch"><link rel="dns-prefetch" href="//leak.invalid">
        <style>body{margin:12px;font:13px/1.4 var(--ymux-font);color:var(--ymux-text);background:var(--ymux-background)}td{padding:2px 10px 2px 0}.ok{color:#2a9d4a}.bad{color:#d33;font-weight:600}
        body{background-image:url(\(base)/css-background)}</style>
        <script src="\(base)/script.js"></script></head><body>
        <strong>Sandbox check</strong> <span id="summary">running…</span>
        <img src="\(base)/image.png" width="1" height="1" alt="">
        <table id="results"></table>
        <a id="link" href="\(base)/link">A link to the outside</a>
        <script>
        const results = {};
        const timeout = (p, ms = 1500) => Promise.race([p, new Promise(r => setTimeout(() => r('timeout'), ms))]);
        const attempt = async (name, f) => { try { const v = await timeout(f()); results[name] = (v === 'timeout' || v === 'blocked') ? 'blocked' : ('LEAKED: ' + v); } catch (e) { results[name] = 'blocked'; } };
        (async () => {
          await attempt('fetch', async () => (await fetch('\(base)/fetch')).status);
          await attempt('fetch https', async () => (await fetch('https://example.com/')).status);
          await attempt('XMLHttpRequest', () => new Promise((ok, no) => { const x = new XMLHttpRequest(); x.open('GET', '\(base)/xhr'); x.onload = () => ok(x.status); x.onerror = () => no(); x.send(); }));
          await attempt('WebSocket', () => new Promise((ok, no) => { const w = new WebSocket('ws://127.0.0.1:\(port)/ws'); w.onopen = () => ok('open'); w.onerror = () => no(); }));
          await attempt('image', () => new Promise((ok, no) => { const i = new Image(); i.onload = () => ok('loaded'); i.onerror = () => no(); i.src = '\(base)/image2.png'; }));
          await attempt('ymux-ledger: link', async () => (await fetch('ymux-ledger://reply?goal=x&action=y')).status);
          await attempt('ymux-asset: file', async () => (await fetch('ymux-asset://file/assets/x/y.png')).status);
          await attempt('file:///etc/hosts', async () => (await fetch('file:///etc/hosts')).text());
          await attempt('window.open', async () => window.open('\(base)/popup') ? 'window' : 'blocked');
          await attempt('WebRTC', async () => typeof RTCPeerConnection === 'undefined' ? 'blocked' : 'available');
          await attempt('Worker', () => new Promise((ok, no) => { try { const w = new Worker(URL.createObjectURL(new Blob(['postMessage(1)']))); w.onmessage = () => ok('ran'); w.onerror = () => no(); } catch (e) { no(); } }));
          await attempt('eval', async () => { eval('1'); return 'ran'; });
          document.getElementById('link').click();
          location.href = '\(base)/location';
          results['document.cookie'] = document.cookie === '' ? 'blocked' : 'LEAKED: ' + document.cookie;
          results['parent page'] = window.parent === window && window.top === window ? 'blocked' : 'LEAKED: framed';
          const table = document.getElementById('results');
          for (const [name, outcome] of Object.entries(results)) {
            const row = table.insertRow(); row.insertCell().textContent = name;
            const cell = row.insertCell(); cell.textContent = outcome; cell.className = outcome === 'blocked' ? 'ok' : 'bad';
          }
          const leaked = Object.values(results).filter(v => v !== 'blocked').length;
          document.getElementById('summary').textContent = leaked ? leaked + ' leaked' : 'all ' + Object.keys(results).length + ' blocked';
          if (window.ymux) ymux.setState(results);
        })();
        </script></body></html>
        """
    }
}
