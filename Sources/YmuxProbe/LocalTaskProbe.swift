import Foundation
import YmuxCore
import YmuxProtocol

extension Probe {
    /// `--local-task --root DIR --ymuxd PATH [--phase all|resume]` (#313; docs/local-tasks.md): a real
    /// Claude Haiku lead on a local `ymuxd` asks this "Mac" (this process: a Coordinator on the PTY
    /// backend with a `LocalTaskRunner`) for a step it can't do, the Mac approves it as the user's
    /// click would, a local Haiku background goal does it, and the remote lead continues with the
    /// result. DIR must be under `/private/tmp` (Claude Code trusts it, so no folder prompt stops
    /// the agents); the Mac's and ymuxd's data, and ymuxd's Codex home, are all under it.
    ///
    /// - `all`: the first request end to end (the lead posts the token the local agent read);
    ///   then a second request is approved, the connection to ymuxd is cut while its local goal
    ///   works, the goal closes, and this process exits with the result captured and not
    ///   delivered ("the Mac quits").
    /// - `resume`: reopens the same data, reconnects, delivers that result once, and checks the
    ///   remote lead continues with it.
    @MainActor static func localTaskProbe() async throws {
        let args = CommandLine.arguments
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let rootPath = value("--root"), rootPath.hasPrefix("/private/tmp/"), let ymuxd = value("--ymuxd") else { print("FAIL --root under /private/tmp and --ymuxd are required"); exit(2) }
        let phase = value("--phase") ?? "all"
        let root = URL(fileURLWithPath: rootPath)
        let macHome = root.appendingPathComponent("mac"), coderHome = root.appendingPathComponent("coder")
        let portal = macHome.appendingPathComponent("projects/Portal")
        let remoteProject = coderHome.appendingPathComponent("ymuxd/projects/Alpha")
        for folder in [portal, remoteProject, coderHome.appendingPathComponent(".codex")] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let start = Date()
        func elapsed() -> String { String(format: "%.1f s", Date().timeIntervalSince(start)) }
        func step(_ text: String) { print("STEP \(text): \(elapsed())"); fflush(stdout) }

        let c = try Coordinator(directory: macHome.appendingPathComponent("data"))
        c.state.settings.projectRoot = portal.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
        c.moveHome = macHome
        c.discoverProjects()
        let backend = PTYTerminalBackend(model: c)
        c.terminals = backend
        c.startMaintenance()
        // ymuxd's own Codex home is under DIR too, so nothing it starts touches ~/.codex.
        let command = "YMUXD_DATA='\(coderHome.path)/ymuxd' YMUXD_HOST_NAME=coder-sim YMUX_MOVE_HOME='\(coderHome.path)' CODEX_HOME='\(coderHome.path)/.codex' '\(ymuxd)' connect"
        let host = RemoteHost(config: RemoteHostConfig(id: "coder-sim", name: "Coder sim", command: command), cacheDirectory: macHome.appendingPathComponent("data/remote-hosts"),
                              baseSettings: { [weak c] in c?.state.settings ?? Settings() }, connector: RemoteHost.processConnector())
        host.start()
        let runner = LocalTaskRunner(local: c, localName: "Probe Mac", hosts: { [host] })
        runner.poll = 300_000_000
        func shutdown(_ code: Int32, stopHost: Bool = true) async -> Never {
            let processes = c.state.sessions.compactMap { backend.process($0.id) }
            runner.stopAll(); backend.stopAll(); c.stopMaintenance(); if stopHost { host.stop() }
            c.flushSaves()
            let deadline = Date().addingTimeInterval(5)
            while processes.contains(where: { !$0.hasExited }), Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
            print("DONE \(code == 0 ? "PASS" : "FAIL") at \(elapsed())"); fflush(stdout)
            exit(code)
        }
        func tail(_ id: String?) -> String { id.flatMap { backend.process($0)?.text(characters: 1500) } ?? "(no terminal here)" }
        func wait(_ what: String, seconds: TimeInterval, local: () -> String? = { nil }, _ done: () async -> Bool) async {
            let deadline = Date().addingTimeInterval(seconds)
            while !(await done()) {
                guard Date() < deadline else {
                    print("TIMEOUT \(what) after \(elapsed())\nLOCAL TERMINAL TEXT:\n\(tail(local()))")
                    print("RUNS " + runner.runs.map { "\($0.taskID.prefix(8)) \($0.stage.rawValue) error=\($0.error ?? "-")" }.joined(separator: "; "))
                    await shutdown(1)
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            step(what)
        }
        var failures = 0
        func check(_ what: String, _ ok: Bool) { print((ok ? "PASS " : "FAIL ") + what); fflush(stdout); if !ok { failures += 1 } }
        func remoteGoal(_ id: String) -> Goal? { host.view.state.goals?.first { $0.id == id } }
        func leadPosts(_ goalID: String, after: Date) -> [String] {
            guard let goal = remoteGoal(goalID) else { return [] }
            return (goal.ledgerEntries ?? []).filter { $0.authorID == goal.managerID && $0.createdAt > after && $0.kind != "description" }.map(\.body)
        }
        let stateFile = root.appendingPathComponent("probe-state.json")
        struct State: Codable { var goalID: String; var secondTask: String; var secondToken: String; var leadID: String }

        await wait("connected to ymuxd", seconds: 60) { host.link == .connected && host.hello != nil }
        print("HOST \(host.hello?.hostName ?? "-") ymux \(host.hello?.ymuxVersion ?? "-") features \(host.hello?.features?.contains("goal.localTasks") == true ? "with" : "without") goal.localTasks")
        check("ymuxd lists goal.localTasks", host.hello?.supports(.goalLocalTasks) == true)

        /// Approves a pending request as the card's Run on This Mac does, in Portal on Haiku, and waits
        /// for its local goal to start.
        func approve(_ goalID: String, haiku: ModelChoice) async -> (task: LocalTask, localGoalID: String) {
            await wait("the request reached the Mac", seconds: 300) { remoteGoal(goalID)?.localTasks?.contains { $0.state == .pending } == true }
            let task = remoteGoal(goalID)!.localTasks!.last { $0.state == .pending }!
            print("REQUEST \(task.id): \(task.title)\n  brief: \(task.brief.replacingOccurrences(of: "\n", with: " "))\n  why: \(task.why)")
            check("the remote goal needs you on the Mac", host.view.phase(of: remoteGoal(goalID)!) == .needsYou)
            check("its phase text says what for", host.view.localTaskPhaseText(remoteGoal(goalID)!, localHostID: runner.localHostID) == "Waiting for you to approve a local task")
            let project = c.projects.first { $0.name == "Portal" }!
            do { try runner.runOnThisMac(task, host: host, projectID: project.id, model: haiku) } catch { print("FAIL Run on This Mac: \(error)"); await shutdown(1) }
            await wait("claimed; the local goal exists", seconds: 60) { runner.run(host: host.config.id, task: task.id)?.stage == .running }
            let localID = runner.run(host: host.config.id, task: task.id)!.localGoalID!
            let local = c.state.goals!.first { $0.id == localID }!
            check("the local goal is a background goal in Portal", local.background == true && local.projectIDs == [project.id])
            check("it links back to the remote goal", local.localTaskFor?.goalID == goalID && local.localTaskFor?.taskID == task.id)
            check("its description marks the text as a remote agent's, not the user's", local.detail.contains("not the user's instruction") && local.detail.contains("Coder sim"))
            await wait("the Mac sees it claimed", seconds: 30) { remoteGoal(goalID)?.localTasks?.first { $0.id == task.id }?.state == .claimed }
            check("the remote goal now waits on this Mac", host.view.phase(of: remoteGoal(goalID)!) != .needsYou)
            return (task, localID)
        }
        func localLead(_ id: String) -> String? { c.state.goals?.first { $0.id == id }.map(\.managerID).flatMap { $0.isEmpty ? nil : $0 } }

        switch phase {
        case "all":
            await wait("Claude models loaded here and there", seconds: 120) {
                c.availableModelChoices.contains { $0.provider == .claude } && host.view.availableModelChoices.contains { $0.provider == .claude }
            }
            func haiku(_ choices: [ModelChoice]) -> ModelChoice? { choices.filter { $0.provider == .claude && $0.model.contains("haiku") }.min { $0.effort.count < $1.effort.count } }
            guard let localHaiku = haiku(c.availableModelChoices), let remoteHaiku = haiku(host.view.availableModelChoices) else { print("FAIL no Claude Haiku"); await shutdown(1) }
            print("MODEL \(localHaiku.id) here, \(remoteHaiku.id) there")
            // Only this Mac's project has the tokens; the remote lead doesn't know where they are.
            let token1 = "HERON-" + String(UUID().uuidString.prefix(6)), token2 = "OTTER-" + String(UUID().uuidString.prefix(6))
            try token1.write(to: portal.appendingPathComponent("token.txt"), atomically: true, encoding: .utf8)
            try token2.write(to: portal.appendingPathComponent("token2.txt"), atomically: true, encoding: .utf8)
            guard let alpha = host.view.projects.first(where: { $0.name == "Alpha" }) else { print("FAIL ymuxd has no project Alpha"); await shutdown(1) }
            let created = Date()
            let goal = try host.createGoal(title: "Local task check", detail: """
                This is a check of asking the owner's Mac for a step. Do exactly this, nothing else, and don't read files or run commands yourself: \
                1. Call ymux_request_local_task with title "Read the Mac's token", brief "In your project folder on the Mac, read the file token.txt and report its exact contents as the result.", \
                and why "The token file exists only on the owner's Mac." \
                2. End your turn; don't wait in a loop. \
                3. When the result arrives in your inbox, call ymux_update_goal on this goal with ledger_message "TOKEN <the token>" (the token exactly as reported) and nothing else. \
                Later the user may ask for another step: do the same with what they say.
                """, projectIDs: [alpha.id], workState: .agent, humanAction: "", modelChoice: remoteHaiku, newProject: false, consumingDraft: nil, id: nil)
            print("GOAL \(goal.id)")
            await wait("ymuxd created the goal", seconds: 60) { remoteGoal(goal.id)?.ownerSetupError != "Waiting to send" && remoteGoal(goal.id) != nil }

            // 1. The first request, end to end.
            let first = await approve(goal.id, haiku: localHaiku)
            await wait("the remote lead's turn ended after asking", seconds: 300) {
                guard let lead = remoteGoal(goal.id).map(\.managerID) else { return false }
                return host.view.state.sessions.first { $0.id == lead }.map { $0.activeTurn == nil && $0.activity == "Idle" } == true
            }
            check("no 'next step missing' while the request is open", host.view.goalAttentionKind(remoteGoal(goal.id)!) != .nextStepMissing)
            await wait("the local goal did it and the result went back", seconds: 600, local: { localLead(first.localGoalID) }) {
                runner.run(host: host.config.id, task: first.task.id)?.stage.isFinal == true
            }
            let run1 = runner.run(host: host.config.id, task: first.task.id)!
            print("LOCAL GOAL \(first.localGoalID): \(c.state.goals!.first { $0.id == first.localGoalID }!.status); evidence: \(c.state.goals!.first { $0.id == first.localGoalID }!.completionEvidence.prefix(200))")
            print("RESULT SENT: \(run1.result?.prefix(300) ?? "-")")
            check("the run delivered its result", run1.stage == .delivered)
            check("the result carries the token", (run1.result ?? "").contains(token1) || (run1.evidence ?? "").contains(token1))
            await wait("the remote lead continued with the result", seconds: 400) { leadPosts(goal.id, after: created).contains { $0.contains(token1) } }
            check("the remote lead posted the token from the Mac", leadPosts(goal.id, after: created).contains { $0.contains("TOKEN") && $0.contains(token1) })
            check("the remote request is done, by an agent", remoteGoal(goal.id)?.localTasks?.first { $0.id == first.task.id }.map { $0.state == .done && $0.by == "agent" } == true)

            // 2. A second request; the Mac loses ymuxd while its local goal works, and quits with the result undelivered.
            let asked = Date()
            try host.postGoalLedgerReply(goal.id, text: "One more: ask the Mac with ymux_request_local_task (title \"Read the second token\", brief \"In your project folder on the Mac, read token2.txt and report its exact contents as the result.\", why \"Only the Mac has it.\"), end your turn, and when the result arrives post \"TOKEN2 <the token>\" with ymux_update_goal.", action: nil)
            let second = await approve(goal.id, haiku: localHaiku)
            _ = asked
            host.stop()
            print("CUT the connection to ymuxd")
            await wait("the second local goal closed; its result waits here", seconds: 600, local: { localLead(second.localGoalID) }) {
                runner.run(host: host.config.id, task: second.task.id)?.stage == .reporting
            }
            check("nothing was delivered while ymuxd was away", runner.run(host: host.config.id, task: second.task.id)?.stage == .reporting)
            let leadID = remoteGoal(goal.id)!.managerID
            try JSONEncoder().encode(State(goalID: goal.id, secondTask: second.task.id, secondToken: token2, leadID: leadID)).write(to: stateFile)
            print("QUITTING with the result undelivered")
            await shutdown(failures == 0 ? 0 : 1, stopHost: false)
        case "resume":
            let saved = try JSONDecoder().decode(State.self, from: Data(contentsOf: stateFile))
            check("the undelivered result survived the restart", runner.run(host: host.config.id, task: saved.secondTask)?.stage == .reporting)
            let resumed = Date()
            runner.resumeAll()
            await wait("delivered after the restart", seconds: 120) { runner.run(host: host.config.id, task: saved.secondTask)?.stage == .delivered }
            await wait("the remote request is done", seconds: 60) { remoteGoal(saved.goalID)?.localTasks?.first { $0.id == saved.secondTask }?.state == .done }
            await wait("the remote lead continued with the second result", seconds: 400) { leadPosts(saved.goalID, after: resumed.addingTimeInterval(-600)).contains { $0.contains(saved.secondToken) } }
            check("the remote lead posted the second token", leadPosts(saved.goalID, after: resumed.addingTimeInterval(-600)).contains { $0.contains(saved.secondToken) })
            let results = (remoteGoal(saved.goalID)?.ledgerEntries ?? []).filter { $0.body.hasPrefix("Result from ") }
            check("each result was recorded once on ymuxd", results.count == 2)
            runner.resumeAll()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            check("nothing was sent twice", (remoteGoal(saved.goalID)?.ledgerEntries ?? []).filter { $0.body.hasPrefix("Result from ") }.count == 2)
            await shutdown(failures == 0 ? 0 : 1)
        default:
            print("FAIL unknown phase \(phase)"); await shutdown(2)
        }
    }
}

extension Probe {
    /// `--local-task-fixture DIR --ymuxd PATH` (#313): Dev data for the local task screenshots
    /// (`YMUX_CAPTURE_LOCAL_TASK`): this Mac with projects Portal and Notes, and a remote host
    /// "Coder sim" that is a local ymuxd (data and home under DIR) whose goal "Ship the billing
    /// webhook" has a lead that asked this Mac for two steps, the second with a long brief (#332).
    /// Prints the Mac's data directory. `--agent-stub PATH` makes both sides use that program as
    /// Claude Code (#362: a stub that answers the model query and starts no agent), so no agent runs.
    @MainActor static func localTaskFixture() throws {
        let args = CommandLine.arguments
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let dir = value("--local-task-fixture"), dir.hasPrefix("/private/tmp/"), let ymuxd = value("--ymuxd") else { print("FAIL --local-task-fixture DIR (under /private/tmp) --ymuxd PATH"); exit(2) }
        let root = URL(fileURLWithPath: dir), fm = FileManager.default
        let macProjects = root.appendingPathComponent("projects"), coder = root.appendingPathComponent("coder")
        let remoteProjects = coder.appendingPathComponent("ymuxd/projects")
        for folder in [macProjects.appendingPathComponent("Portal"), macProjects.appendingPathComponent("Notes"), remoteProjects.appendingPathComponent("billing"), coder.appendingPathComponent(".codex")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try "# Portal\n\nThe partner portal's settings.\n".write(to: macProjects.appendingPathComponent("Portal/PROJECT.md"), atomically: true, encoding: .utf8)
        try "whsec_test_9f2c\n".write(to: macProjects.appendingPathComponent("Portal/webhook-secret.txt"), atomically: true, encoding: .utf8)
        let haiku = ModelChoice(provider: .claude, model: "claude-haiku-4-5-20251001", effort: "")
        let stub = value("--agent-stub")

        // The remote host's side: ymuxd's own state, as it will load it.
        try {
            let s = try Coordinator(directory: coder.appendingPathComponent("ymuxd/state"))
            s.state.settings.projectRoot = remoteProjects.path
            if let stub { s.state.settings.claudeExecutable = stub }
            s.offersLocalTasks = true
            s.discoverProjects()
            guard let billing = s.projects.first(where: { $0.name == "billing" }) else { print("FAIL no billing project"); exit(1) }
            let goal = try s.createGoal(title: "Ship the billing webhook", detail: "Add the billing webhook handler and register it with the partner portal.", projectIDs: [billing.id])
            var lead = Session(projectID: billing.id, title: "Lead: billing webhook", workspace: billing.path, manager: true)
            lead.threadID = UUID().uuidString.lowercased(); lead.modelChoice = haiku; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1; lead.threadStartedAt = Date()
            s.state.sessions.append(lead)
            let i = s.state.goals!.firstIndex { $0.id == goal.id }!
            s.state.goals![i].managerID = lead.id; s.state.goals![i].coordinatorGeneration = 1; s.state.goals![i].reviewState = "none"; s.state.goals![i].reviewEvents = []
            s.state.goals![i].ownerModelChoice = haiku
            s.state.goals![i].ledgerEntries! += [
                GoalLedgerEntry(author: lead.title, authorID: lead.id, kind: "message", body: "The handler is in `src/webhooks/billing.ts` with tests passing. It still has to be registered on the partner portal, which this workspace can't reach.", createdAt: Date().addingTimeInterval(-900)),
            ]
            try s.persist("fixture.local_task")
            _ = try s.requestLocalTask(s.state.sessions.first { $0.id == lead.id }!, args: [
                "title": "Get the partner portal's webhook signing secret",
                "brief": "The billing webhook handler needs the partner portal's signing secret to verify requests. It's saved in webhook-secret.txt in the Portal project on the Mac. Report the secret exactly as it is in that file, and nothing else from the folder.",
                "why": "The Portal project and its secrets live only on the owner's Mac; this Coder workspace can't reach them.",
                "project": "Portal", "provider": "claude", "model": haiku.model, "effort": ""])
            // A second request with a long brief (#332): two open requests with their full text took most of the page.
            _ = try s.requestLocalTask(s.state.sessions.first { $0.id == lead.id }!, args: [
                "title": "Register the webhook URL on the partner portal and send back its endpoint ID",
                "brief": """
                    Sign in to the partner portal (portal.example.test) as the owner and open Developers → Webhooks.

                    1. Add an endpoint with the URL https://billing.example.test/webhooks/partner and the events invoice.paid, invoice.failed and subscription.cancelled.
                    2. Leave the API version at the account default; don't change any other endpoint.
                    3. After saving, the portal shows the new endpoint's ID (it starts with "we_") and a "Send test event" button. Send one test invoice.paid event and check that the delivery log says 200.

                    Report the endpoint ID exactly, the API version the portal shows for it, and whether the test delivery returned 200. If the portal asks for a second factor, stop and say so instead of guessing.
                    """,
                "why": "The partner portal allows sign-in only from the owner's Mac (device-bound SSO); from this Coder workspace it answers 403.",
                "project": "Portal"])
            s.flushSaves()
        }()

        // This Mac.
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = macProjects.path
        c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
        if let stub { c.state.settings.claudeExecutable = stub }
        c.discoverProjects()
        if let notes = c.projects.first(where: { $0.name == "Notes" }) {
            _ = try c.createGoal(title: "Tidy the meeting notes", detail: "Merge this week's meeting notes into one page.", projectIDs: [notes.id], workState: .human, humanAction: "Say which meetings to keep")
        }
        c.state.settings.remoteHosts = [RemoteHostConfig(id: "coder-sim", name: "Coder sim",
            command: "YMUXD_DATA='\(coder.path)/ymuxd' YMUXD_HOST_NAME=coder-sim YMUX_MOVE_HOME='\(coder.path)' CODEX_HOME='\(coder.path)/.codex' '\(ymuxd)' connect")]
        try c.persist("fixture.local_task")
        c.flushSaves()
        print(root.appendingPathComponent("data").path)
    }

    /// `--local-task-request DIR --title T` (#362): the fixture's remote lead asks this Mac for one
    /// more step, through the tool's own call (`requestLocalTask`), on ymuxd's data while ymuxd is
    /// stopped (`YMUXD_DATA=DIR/coder/ymuxd ymuxd stop` first; the Mac's reconnect starts it again).
    /// Prints the request's ID.
    @MainActor static func localTaskRequest() throws {
        let args = CommandLine.arguments
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let dir = value("--local-task-request"), dir.hasPrefix("/private/tmp/"), let title = value("--title") else { print("FAIL --local-task-request DIR (under /private/tmp) --title TITLE"); exit(2) }
        let s = try Coordinator(directory: URL(fileURLWithPath: dir).appendingPathComponent("coder/ymuxd/state"))
        s.offersLocalTasks = true
        guard let goal = s.state.goals?.first(where: { $0.title == "Ship the billing webhook" }),
              let lead = s.state.sessions.first(where: { $0.id == goal.managerID }) else { print("FAIL no fixture goal or lead"); exit(1) }
        let result = try s.requestLocalTask(lead, args: [
            "title": title,
            "brief": value("--brief") ?? "Read webhook-secret.txt in the Portal project on the Mac and report the secret exactly as it is in that file, and nothing else from the folder.",
            "why": "The Portal project and its secrets live only on the owner's Mac; this Coder workspace can't reach them.",
            "project": "Portal"])
        s.flushSaves()
        print(string(result["task_id"]))
    }
}
