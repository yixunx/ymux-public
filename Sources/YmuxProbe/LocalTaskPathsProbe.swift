import Foundation
import YmuxCore
import YmuxProtocol

extension Probe {
    /// `--local-task-paths --root DIR --ymuxd PATH [--phase all|restart] [--only a,b,…]` (#333): every way
    /// a user meets a remote goal's request for a local task, with real Claude Haiku leads on a local
    /// `ymuxd` and this process as the Mac (a Coordinator on the PTY backend, a `LocalTaskRunner` and a
    /// `RemoteHost`, the app's own core code; the buttons are the runner's calls the card makes). Each
    /// path prints `SNAP` lines with what the remote goal's page would show (rows, phase, the window's
    /// subtitle, Needs you, the discussion's last lines), the request's state on ymuxd, this Mac's
    /// record and the remote lead's posts, and `PASS`/`FAIL` checks. DIR is under `/private/tmp`.
    ///
    /// - `all`: the paths below; the last one leaves a local goal running and exits like a quit.
    /// - `restart`: reopens the same data like a relaunch: the running one resumes and delivers,
    ///   and no request that ended comes back.
    @MainActor static func localTaskPathsProbe() async throws {
        let args = CommandLine.arguments
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let rootPath = value("--root"), rootPath.hasPrefix("/private/tmp/"), let ymuxd = value("--ymuxd") else { print("FAIL --root under /private/tmp and --ymuxd are required"); exit(2) }
        let phase = value("--phase") ?? "all"
        let only = value("--only").map { Set($0.split(separator: ",").map(String.init)) }
        let root = URL(fileURLWithPath: rootPath)
        let macHome = root.appendingPathComponent("mac"), coderHome = root.appendingPathComponent("coder")
        let portal = macHome.appendingPathComponent("projects/Portal")
        let remoteProject = coderHome.appendingPathComponent("ymuxd/projects/Alpha")
        for folder in [portal, remoteProject, coderHome.appendingPathComponent(".codex")] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let start = Date()
        func elapsed() -> String { String(format: "%.0f s", Date().timeIntervalSince(start)) }
        func say(_ text: String) { print(text); fflush(stdout) }

        let c = try Coordinator(directory: macHome.appendingPathComponent("data"))
        c.state.settings.projectRoot = portal.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
        c.moveHome = macHome
        c.discoverProjects()
        let backend = PTYTerminalBackend(model: c)
        c.terminals = backend
        c.startMaintenance()
        let command = "YMUXD_DATA='\(coderHome.path)/ymuxd' YMUXD_HOST_NAME=coder-sim YMUX_MOVE_HOME='\(coderHome.path)' CODEX_HOME='\(coderHome.path)/.codex' '\(ymuxd)' connect"
        let host = RemoteHost(config: RemoteHostConfig(id: "coder-sim", name: "Coder sim", command: command), cacheDirectory: macHome.appendingPathComponent("data/remote-hosts"),
                              baseSettings: { [weak c] in c?.state.settings ?? Settings() }, connector: RemoteHost.processConnector())
        let runner = LocalTaskRunner(local: c, localName: "Probe Mac", hosts: { [host] })
        runner.poll = 300_000_000
        // As the app does: resume this Mac's records at launch and whenever the host connects.
        var wasConnected = false
        let watch = Task { @MainActor in
            while !Task.isCancelled {
                let connected = host.link == .connected
                if connected && !wasConnected { runner.resumeAll() }
                wasConnected = connected
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        host.start()
        runner.resumeAll()
        var failures = 0
        func check(_ what: String, _ ok: Bool) { say((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
        func shutdown(_ code: Int32, stopHost: Bool = true) async -> Never {
            watch.cancel()
            let processes = c.state.sessions.compactMap { backend.process($0.id) }
            runner.stopAll(); backend.stopAll(); c.stopMaintenance(); if stopHost { host.stop() }
            c.flushSaves()
            let deadline = Date().addingTimeInterval(5)
            while processes.contains(where: { !$0.hasExited }), Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
            say("DONE \(code == 0 && failures == 0 ? "PASS" : "FAIL") (\(failures) failed checks) at \(elapsed())")
            exit(code == 0 && failures == 0 ? 0 : 1)
        }
        /// Waits without ending the run; false when it timed out.
        func wait(_ what: String, seconds: TimeInterval, _ done: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() {
                guard Date() < deadline else { say("TIMEOUT \(what) at \(elapsed())"); return false }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            say("STEP \(what): \(elapsed())"); return true
        }
        func goal(_ id: String) -> Goal? { host.view.state.goals?.first { $0.id == id } }
        func tasks(_ id: String) -> [LocalTask] { goal(id)?.localTasks ?? [] }
        func leadPosts(_ id: String) -> [String] {
            guard let g = goal(id) else { return [] }
            return (g.ledgerEntries ?? []).filter { $0.authorID == g.managerID && $0.kind != "description" }.map(\.body)
        }
        func leadIdle(_ id: String) -> Bool {
            guard let lead = goal(id)?.managerID else { return false }
            return host.view.state.sessions.first { $0.id == lead }.map { $0.activeTurn == nil && $0.activity == "Idle" } == true
        }
        /// What the remote goal's page and the sidebar show, and the state on both sides.
        func snap(_ label: String, _ id: String) {
            guard let g = goal(id) else { say("SNAP \(label): no goal"); return }
            let rows = runner.shownRows(g, on: host).map { "\($0.task.title.prefix(24))=\($0.status)" }
            let states = (g.localTasks ?? []).map { t in "\(t.title.prefix(24)):\(t.state.rawValue)" + (runner.run(host: host.config.id, task: t.id).map { "/\($0.stage.rawValue)" + ($0.error.map { " err=\($0)" } ?? "") } ?? "") }
            let needs = host.view.needsYouItems().filter { if case .localTask(let gid, _) = $0.kind { return gid == id }; return false }.count
            let lines = (g.ledgerEntries ?? []).suffix(4).map { "    [\($0.kind)] \($0.author): \($0.body.replacingOccurrences(of: "\n", with: " ").prefix(150))" }
            say("SNAP \(label) @\(elapsed()): goal \(g.status) phase \(host.view.phase(of: g).title); subtitle \(host.view.localTaskPhaseText(g, localHostID: runner.localHostID) ?? "-"); "
                + "needs-you items \(needs); labels \(host.view.goalLabels(g)); rows \(rows); tasks \(states)\n" + lines.joined(separator: "\n"))
        }

        guard await wait("connected to ymuxd", seconds: 60, { host.link == .connected && host.hello != nil }) else { await shutdown(1) }
        check("ymuxd lists goal.localTasks", host.hello?.supports(.goalLocalTasks) == true)
        guard await wait("Claude models loaded here and there", seconds: 120, {
            c.availableModelChoices.contains { $0.provider == .claude } && host.view.availableModelChoices.contains { $0.provider == .claude }
        }) else { await shutdown(1) }
        func haiku(_ choices: [ModelChoice]) -> ModelChoice? { choices.filter { $0.provider == .claude && $0.model.contains("haiku") }.min { $0.effort.count < $1.effort.count } }
        guard let localHaiku = haiku(c.availableModelChoices), let remoteHaiku = haiku(host.view.availableModelChoices),
              let alpha = host.view.projects.first(where: { $0.name == "Alpha" }), let portalProject = c.projects.first(where: { $0.name == "Portal" }) else { say("FAIL no Haiku or projects"); await shutdown(1) }
        let stateFile = root.appendingPathComponent("paths-state.json")

        /// A remote goal whose Haiku lead asks for one step (or more), scripted unless `natural`.
        func remoteGoal(_ key: String, title: String, detail: String) throws -> String {
            let made = try host.createGoal(title: title, detail: detail, projectIDs: [alpha.id], workState: .agent, humanAction: "", modelChoice: remoteHaiku, newProject: false, consumingDraft: nil, id: nil)
            say("GOAL \(key) \(made.id): \(title)")
            return made.id
        }
        func scripted(_ stepTitle: String, brief: String, after: String = "") -> String {
            """
            This is a check of asking the owner's Mac for a step. Don't read files or run commands yourself. \
            1. Call ymux_request_local_task once with title "\(stepTitle)", brief "\(brief)", and why "Only the owner's Mac has it." \
            2. End your turn; don't wait in a loop. \
            3. When a result, a decline or a cancellation arrives in your inbox, call ymux_update_goal on this goal with ledger_message \
            "GOT <one line: the result, or DECLINED/CANCELLED and the reason>" and end your turn. Don't ask for the step again. \(after)
            """
        }
        func pending(_ id: String, count: Int = 1, seconds: TimeInterval = 240) async -> [LocalTask] {
            _ = await wait("\(goal(id)?.title ?? id): \(count) request(s) reached the Mac", seconds: seconds) { tasks(id).filter { $0.state == .pending }.count >= count }
            return tasks(id).filter { $0.state == .pending }
        }
        func runFinal(_ t: LocalTask) -> Bool { runner.run(host: host.config.id, task: t.id)?.stage.isFinal == true }
        func remoteState(_ t: LocalTask) -> LocalTask.State? { tasks(t.goalID).first { $0.id == t.id }?.state }
        func noRow(_ t: LocalTask) -> Bool { goal(t.goalID).map { g in !runner.shownTasks(g, on: host).contains { $0.task.id == t.id } } ?? true }
        func notNeedsYou(_ id: String) -> Bool {
            guard let g = goal(id) else { return true }
            return host.view.localTaskPhaseText(g, localHostID: runner.localHostID) != "Waiting for you to approve a local task"
                && !host.view.needsYouItems().contains { if case .localTask(let gid, _) = $0.kind { return gid == id }; return false }
        }
        func wants(_ key: String) -> Bool { only?.contains(key) ?? true }
        /// What the lead's "Asked the Mac for a local task" line ends with (#333).
        func lineStatus(_ t: LocalTask) -> String? {
            guard let g = goal(t.goalID) else { return nil }
            return (g.ledgerEntries ?? []).compactMap { host.view.localTask(askedIn: $0, of: g) }.first { $0.id == t.id }
                .map { WorkspaceView.localTaskLineStatus($0, localHostID: runner.localHostID) }
        }

        switch phase {
        case "all":
            // Start every path's remote goal at once; their Haiku leads ask in parallel.
            var goals: [String: String] = [:]
            if wants("run") { goals["run"] = try remoteGoal("run", title: "Path run", detail: scripted("Read the Mac's token", brief: "In your project folder on the Mac, read token.txt and report its exact contents as the result.")) }
            if wants("myself") { goals["myself"] = try remoteGoal("myself", title: "Path myself", detail: scripted("Tell me the Wi-Fi name", brief: "Report the Wi-Fi network name the Mac is on.")) }
            if wants("decline") {
                // As a real goal would put it: the lead decides on its own to ask the Mac.
                goals["decline"] = try remoteGoal("decline", title: "Register the billing webhook", detail: """
                    Register the billing webhook https://billing.example.test/webhooks/partner on the partner portal (portal.example.test) and record the endpoint ID it gets. \
                    The portal accepts sign-ins only from the owner's Mac; this server gets 403 from it, so don't try it from here.
                    """)
            }
            if wants("declineBare") { goals["declineBare"] = try remoteGoal("declineBare", title: "Path decline without a reason", detail: scripted("Check the Mac's printer", brief: "Report whether the Mac's default printer is online.")) }
            if wants("withdraw") { goals["withdraw"] = try remoteGoal("withdraw", title: "Path lead withdrawal", detail: scripted("Check the Mac's network", brief: "Report the Mac's current network name.")) }
            if wants("cancel") { goals["cancel"] = try remoteGoal("cancel", title: "Path cancel", detail: scripted("List the Portal folder", brief: "List the files in your project folder on the Mac and report their names.")) }
            if wants("closePending") { goals["closePending"] = try remoteGoal("closePending", title: "Path close while pending", detail: scripted("Read the Mac's clock", brief: "Report the Mac's current time.")) }
            if wants("closeRunning") { goals["closeRunning"] = try remoteGoal("closeRunning", title: "Path close while running", detail: scripted("Count the Portal files", brief: "Count the files in your project folder on the Mac and report the number.")) }
            // A Haiku lead told to repeat a call treats it as a prompt injection and makes none, so the same
            // step asked twice is `LocalTaskTests.testAskingForTheSameOpenStepAgainReturnsTheSameRequest`.
            if only?.contains("twice") == true { goals["twice"] = try remoteGoal("twice", title: "Path asked twice", detail: """
                This is a check. Don't read files or run commands yourself. Call ymux_request_local_task with title "Read the Mac's token", \
                brief "In your project folder on the Mac, read token.txt and report its exact contents.", why "Only the owner's Mac has it." \
                Then call it again with exactly the same arguments, as if you weren't sure the first one went through. Then end your turn. \
                When anything arrives in your inbox, call ymux_update_goal with ledger_message "GOT <one line>" and end your turn.
                """) }
            if wants("two") { goals["two"] = try remoteGoal("two", title: "Path two requests", detail: """
                This is a check. Don't read files or run commands yourself. Call ymux_request_local_task twice: first with title "Step A", brief "Report the word ALPHA.", \
                why "Only the owner's Mac has it."; then with title "Step B", brief "Report the word BRAVO.", why "Only the owner's Mac has it." Then end your turn. \
                For each result or decline that arrives in your inbox, call ymux_update_goal with ledger_message "GOT <A or B>: <one line>". Don't ask again.
                """) }
            if wants("offline") { goals["offline"] = try remoteGoal("offline", title: "Path decline while offline", detail: scripted("Check the Mac's disk", brief: "Report the Mac's free disk space.")) }
            if wants("quit") { goals["quit"] = try remoteGoal("quit", title: "Path quit while running", detail: scripted("Read the second token", brief: "In your project folder on the Mac, read token2.txt and report its exact contents as the result.")) }
            let token = "HERON-" + String(UUID().uuidString.prefix(6)), token2 = "OTTER-" + String(UUID().uuidString.prefix(6))
            try token.write(to: portal.appendingPathComponent("token.txt"), atomically: true, encoding: .utf8)
            try token2.write(to: portal.appendingPathComponent("token2.txt"), atomically: true, encoding: .utf8)
            say("MODEL \(localHaiku.id) here, \(remoteHaiku.id) there")

            // Run on This Mac → the local goal does it → the result goes back → the lead goes on.
            if let id = goals["run"], let t = await pending(id).first {
                snap("run/pending", id)
                check("run: the pending request needs you", !notNeedsYou(id))
                try runner.runOnThisMac(t, host: host, projectID: portalProject.id, model: localHaiku)
                _ = await wait("run: running here", seconds: 60) { runner.run(host: host.config.id, task: t.id)?.stage == .running && remoteState(t) == .claimed }
                snap("run/running", id)
                check("run: running doesn't need you", notNeedsYou(id))
                _ = await wait("run: delivered", seconds: 600) { runFinal(t) && remoteState(t) == .done }
                _ = await wait("run: the lead posted the result", seconds: 300) { leadPosts(id).contains { $0.contains(token) } }
                snap("run/done", id)
                check("run: the request line says done on Probe Mac", lineStatus(t) == "done on Probe Mac")
                check("run: delivered, done on ymuxd, the lead has the token, no row", runner.run(host: host.config.id, task: t.id)?.stage == .delivered && remoteState(t) == .done && leadPosts(id).contains { $0.contains(token) } && noRow(t))
                let local = runner.run(host: host.config.id, task: t.id)?.localGoalID.flatMap { lid in c.state.goals?.first { $0.id == lid } }
                check("run: the local goal is closed", local?.status == "done")
            }
            // The lead changes approach after requesting a step; it withdraws through the real tool.
            if let id = goals["withdraw"], let t = await pending(id).first {
                snap("withdraw/pending", id)
                check("withdraw: pending needs you", !notNeedsYou(id))
                _ = await wait("withdraw: lead idle", seconds: 120) { leadIdle(id) }
                try host.postGoalLedgerReply(id, text: "Change of approach: the network check is no longer needed. Withdraw the local task you requested using ymux_cancel_local_task, reason: Using the server-only approach. Then end your turn; don't request another local task.", action: nil)
                _ = await wait("withdraw: lead withdrew the task", seconds: 240) { remoteState(t) == .cancelled }
                snap("withdraw/cancelled", id)
                check("withdraw: cancelled by the lead, no row, no Needs you or subtitle", tasks(id).first { $0.id == t.id }?.by == "lead" && noRow(t) && notNeedsYou(id) && goal(id).map { host.view.localTaskPhaseText($0, localHostID: runner.localHostID) == nil } == true)
                check("withdraw: discussion request says withdrawn by the lead", lineStatus(t) == "withdrawn by the lead")
            }
            // I'll Do It Myself.
            if let id = goals["myself"], let t = await pending(id).first {
                try runner.doItMyself(t, host: host, result: "The Mac is on the network PROBE-NET-5.")
                _ = await wait("myself: done", seconds: 60) { runFinal(t) && remoteState(t) == .done }
                _ = await wait("myself: the lead posted it", seconds: 300) { leadPosts(id).contains { $0.contains("PROBE-NET-5") } }
                snap("myself/done", id)
                check("myself: done by the user, the lead has it, no row, nothing needs you", remoteState(t) == .done && tasks(id).first?.by == "user" && leadPosts(id).contains { $0.contains("PROBE-NET-5") } && noRow(t) && notNeedsYou(id))
            }
            // Decline with a reason, on a goal whose lead decided by itself to ask.
            if let id = goals["decline"], let t = await pending(id, seconds: 300).first {
                snap("decline/pending", id)
                try runner.decline(t, host: host, reason: "I'll register it myself later this week.")
                _ = await wait("decline: sent", seconds: 60) { runFinal(t) && remoteState(t) == .declined }
                snap("decline/declined", id)
                check("decline: the request line says declined", lineStatus(t) == "declined")
                check("decline: declined on ymuxd with the reason, no row, nothing needs you", remoteState(t) == .declined && tasks(id).first { $0.id == t.id }?.result == "I'll register it myself later this week." && noRow(t) && notNeedsYou(id))
                _ = await wait("decline: the lead's turn after the note", seconds: 300) { leadIdle(id) && (goal(id)?.ledgerEntries ?? []).last.map { $0.authorID == goal(id)?.managerID } == true }
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                snap("decline/after the lead", id)
                say("DECLINE LEAD POSTS:\n  " + leadPosts(id).joined(separator: "\n  ").replacingOccurrences(of: "\n\n", with: "\n  "))
                check("decline: the lead didn't ask again", tasks(id).filter { $0.state.isOpen }.isEmpty)
                check("decline: nothing about it is left on the page", runner.shownTasks(goal(id)!, on: host).isEmpty && notNeedsYou(id))
            }
            // Decline without a reason.
            if let id = goals["declineBare"], let t = await pending(id).first {
                try runner.decline(t, host: host, reason: "")
                _ = await wait("declineBare: sent", seconds: 60) { runFinal(t) && remoteState(t) == .declined }
                _ = await wait("declineBare: the lead acknowledged", seconds: 300) { leadPosts(id).contains { $0.contains("GOT") } }
                snap("declineBare/after", id)
                check("declineBare: declined, no reason, the lead was told, no row", remoteState(t) == .declined && tasks(id).first?.result == nil && leadPosts(id).contains { $0.contains("DECLINED") } && noRow(t) && notNeedsYou(id))
            }
            // Cancel while its local goal runs.
            if let id = goals["cancel"], let t = await pending(id).first {
                try runner.runOnThisMac(t, host: host, projectID: portalProject.id, model: localHaiku)
                _ = await wait("cancel: running", seconds: 60) { runner.run(host: host.config.id, task: t.id)?.stage == .running && remoteState(t) == .claimed }
                let localID = runner.run(host: host.config.id, task: t.id)?.localGoalID
                try runner.cancel(remoteState(t) == .claimed ? tasks(id).first { $0.id == t.id }! : t, host: host)
                _ = await wait("cancel: sent", seconds: 60) { runFinal(t) && remoteState(t) == .cancelled }
                _ = await wait("cancel: the lead acknowledged", seconds: 300) { leadPosts(id).contains { $0.uppercased().contains("CANCEL") } }
                snap("cancel/after", id)
                let local = c.state.goals?.first { $0.id == localID }
                let localAgents = c.state.sessions.filter { $0.coordinatorGoalID == localID || local?.managerID == $0.id }
                check("cancel: cancelled on ymuxd, the local goal closed, its agents stopped, the lead told, no row",
                      remoteState(t) == .cancelled && local?.status == "done" && localAgents.allSatisfy { $0.activeTurn == nil } && leadPosts(id).contains { $0.contains("CANCELLED") } && noRow(t))
            }
            // The remote goal closed while the request waits for you.
            if let id = goals["closePending"], let t = await pending(id).first {
                try host.markGoalDone(id, stopAgents: true, now: Date())
                _ = await wait("closePending: cancelled there", seconds: 60) { remoteState(t) == .cancelled }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                snap("closePending/after", id)
                check("closePending: no row, nothing needs you, no record here", noRow(t) && notNeedsYou(id) && runner.run(host: host.config.id, task: t.id) == nil)
            }
            // The remote goal closed while its local goal runs here.
            if let id = goals["closeRunning"], let t = await pending(id).first {
                try runner.runOnThisMac(t, host: host, projectID: portalProject.id, model: localHaiku)
                _ = await wait("closeRunning: running", seconds: 60) { runner.run(host: host.config.id, task: t.id)?.stage == .running && remoteState(t) == .claimed }
                let localID = runner.run(host: host.config.id, task: t.id)?.localGoalID
                try host.markGoalDone(id, stopAgents: true, now: Date())
                _ = await wait("closeRunning: this Mac closed its local goal", seconds: 120) { runFinal(t) }
                snap("closeRunning/after", id)
                check("closeRunning: cancelled there, the local goal closed here, no row",
                      remoteState(t) == .cancelled && c.state.goals?.first { $0.id == localID }?.status == "done" && noRow(t))
            }
            // The same step asked twice.
            if let id = goals["twice"] {
                _ = await pending(id)
                _ = await wait("twice: the lead's turn ended", seconds: 300) { leadIdle(id) }
                snap("twice/asked", id)
                let open = tasks(id).filter { $0.state == .pending }
                say("TWICE open requests: \(open.count)")
                check("twice: one request for the same step", open.count == 1)
                for t in open { try? runner.decline(t, host: host, reason: "Not needed for this check.") }
                _ = await wait("twice: all declined", seconds: 60) { tasks(id).allSatisfy { !$0.state.isOpen } }
            }
            // Two requests at once: one done by hand, one declined.
            if let id = goals["two"] {
                let open = await pending(id, count: 2)
                snap("two/pending", id)
                check("two: two rows", goal(id).map { runner.shownRows($0, on: host).count } == 2)
                if let a = open.first(where: { $0.title.contains("A") }), let b = open.first(where: { $0.title.contains("B") }) {
                    try runner.doItMyself(a, host: host, result: "ALPHA")
                    try runner.decline(b, host: host, reason: "Only A is needed.")
                    _ = await wait("two: both sent", seconds: 60) { runFinal(a) && runFinal(b) }
                    _ = await wait("two: the lead acknowledged both", seconds: 300) { leadPosts(id).filter { $0.contains("GOT") }.count >= 2 || leadPosts(id).contains { $0.contains("ALPHA") && $0.contains("B") } }
                    snap("two/after", id)
                    check("two: A done, B declined, no rows", remoteState(a) == .done && remoteState(b) == .declined && noRow(a) && noRow(b))
                }
            }
            // Decline while ymuxd can't be reached: it waits, then goes once it's back.
            if let id = goals["offline"], let t = await pending(id).first {
                host.stop()
                try runner.decline(t, host: host, reason: "Declined while offline.")
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                snap("offline/waiting", id)
                check("offline: declined here, the goal no longer needs you while ymuxd is away", notNeedsYou(id) && goal(id).map { host.view.phase(of: $0) != .needsYou } == true)
                check("offline: the row says it waits to decline", runner.run(host: host.config.id, task: t.id)?.stage == .declining && goal(id).map { runner.shownRows($0, on: host).first { $0.task.id == t.id }?.status == .sending } == true)
                // ymuxd itself restarts while the Mac is away.
                let stop = Process(); stop.executableURL = URL(fileURLWithPath: ymuxd); stop.arguments = ["stop"]
                stop.environment = ProcessInfo.processInfo.environment.merging(["YMUXD_DATA": coderHome.path + "/ymuxd"]) { $1 }
                try? stop.run(); stop.waitUntilExit()
                host.start()
                _ = await wait("offline: declined after reconnecting", seconds: 120) { runFinal(t) && remoteState(t) == .declined }
                snap("offline/after", id)
                check("offline: declined once, no row", remoteState(t) == .declined && noRow(t) && (goal(id)?.ledgerEntries ?? []).filter { $0.body.hasPrefix("Declined on") }.count == 1)
            }
            // Quit while a local goal runs: this process exits like the app's quit; `restart` goes on.
            var quitTask: String?
            if let id = goals["quit"], let t = await pending(id).first {
                try runner.runOnThisMac(t, host: host, projectID: portalProject.id, model: localHaiku)
                _ = await wait("quit: running", seconds: 60) { runner.run(host: host.config.id, task: t.id)?.stage == .running && remoteState(t) == .claimed }
                quitTask = t.id
                snap("quit/running", id)
            }
            let ended = goals.values.flatMap { tasks($0) }.filter { !$0.state.isOpen }.map(\.id)
            struct Saved: Codable { var goals: [String: String]; var quitTask: String?; var token2: String; var ended: [String] }
            try JSONEncoder().encode(Saved(goals: goals, quitTask: quitTask, token2: token2, ended: ended)).write(to: stateFile)
            say("QUITTING with \(quitTask == nil ? "nothing" : "a local goal") running; \(ended.count) requests ended")
            await shutdown(0)
        case "restart":
            struct Saved: Codable { var goals: [String: String]; var quitTask: String?; var token2: String; var ended: [String] }
            let saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: stateFile))
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            for (key, id) in saved.goals.sorted(by: { $0.key < $1.key }) { snap("restart/\(key)", id) }
            let revived = saved.goals.values.compactMap(goal).flatMap { g in runner.shownTasks(g, on: host).map(\.task.id) }.filter { saved.ended.contains($0) }
            check("restart: no request that ended has a row again", revived.isEmpty)
            if let id = saved.goals["quit"], let taskID = saved.quitTask {
                let run = runner.run(host: host.config.id, task: taskID)
                say("QUIT run after restart: \(run?.stage.rawValue ?? "-"); local goal \(run?.localGoalID.flatMap { lid in c.state.goals?.first { $0.id == lid }?.status } ?? "-")")
                _ = await wait("quit: the local goal finished after the restart and its result went back", seconds: 600) { runner.run(host: host.config.id, task: taskID)?.stage.isFinal == true }
                _ = await wait("quit: the lead posted it", seconds: 300) { leadPosts(id).contains { $0.contains(saved.token2) } }
                snap("restart/quit after", id)
                check("quit: delivered after the restart, the lead has it", runner.run(host: host.config.id, task: taskID)?.stage == .delivered && leadPosts(id).contains { $0.contains(saved.token2) })
            }
            check("restart: still no ended request has a row", saved.goals.values.compactMap(goal).flatMap { g in runner.shownTasks(g, on: host).map(\.task.id) }.filter { saved.ended.contains($0) }.isEmpty)
            await shutdown(0)
        default:
            say("FAIL unknown phase \(phase)"); await shutdown(2)
        }
    }
}
