import Foundation
import YmuxCore
import YmuxProtocol

extension Probe {
    /// `--goal-move --root DIR --ymuxd PATH [--phase all|die|resume]` (#307): moves a goal with a
    /// real Claude Haiku lead and worker from an isolated "Mac" (this process: a Coordinator on
    /// the PTY backend with a `GoalMover`) to a local `ymuxd` and back, on one machine, with
    /// separate data and home folders (`YMUX_MOVE_HOME`). DIR must be under `/private/tmp`,
    /// which Claude Code trusts, so no folder-trust prompt stops the agents.
    ///
    /// - `all`: the lead remembers a secret word and starts a worker; the goal moves to ymuxd
    ///   (the checkout's uncommitted change, the conversation, the worker); the lead is asked
    ///   the word there, after the Mac's copy of its transcript is renamed away; the goal moves
    ///   back and is asked again; then ymuxd is killed (SIGKILL) during a third move, which
    ///   must finish after it restarts. A sampler counts the lead's Claude processes all along:
    ///   never more than one.
    /// - `die`: starts a move back to this "Mac" and kills this process once the Mac has
    ///   imported it, before the handover. `resume`: reopens the same data and finishes it.
    @MainActor static func goalMoveProbe() async throws {
        let args = CommandLine.arguments
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let rootPath = value("--root"), rootPath.hasPrefix("/private/tmp/"), let ymuxd = value("--ymuxd") else { print("FAIL --root under /private/tmp and --ymuxd are required"); exit(2) }
        let phase = value("--phase") ?? "all"
        let root = URL(fileURLWithPath: rootPath)
        let macHome = root.appendingPathComponent("mac"), coderHome = root.appendingPathComponent("coder")
        let project = macHome.appendingPathComponent("projects/Alpha")
        let checkout = macHome.appendingPathComponent("git/repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coderHome, withIntermediateDirectories: true)
        let start = Date()
        func elapsed() -> String { String(format: "%.1f s", Date().timeIntervalSince(start)) }
        func step(_ text: String) { print("STEP \(text): \(elapsed())"); fflush(stdout) }

        let c = try Coordinator(directory: macHome.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
        c.moveHome = macHome
        c.discoverProjects()
        let backend = PTYTerminalBackend(model: c)
        c.terminals = backend
        c.startMaintenance()
        let command = "YMUXD_DATA='\(coderHome.path)/ymuxd' YMUXD_HOST_NAME=coder-sim YMUX_MOVE_HOME='\(coderHome.path)' '\(ymuxd)' connect"
        let host = RemoteHost(config: RemoteHostConfig(id: "coder-sim", name: "Coder sim", command: command), cacheDirectory: macHome.appendingPathComponent("data/remote-hosts"),
                              baseSettings: { [weak c] in c?.state.settings ?? Settings() }, connector: RemoteHost.processConnector())
        host.start()
        let mover = GoalMover(local: c, localName: "Probe Mac", hosts: { [host] })
        func tail(_ id: String?) -> String { id.flatMap { backend.process($0)?.text(characters: 1200) } ?? "(no terminal here)" }
        func shutdown(_ code: Int32) async -> Never {
            let processes = c.state.sessions.compactMap { backend.process($0.id) }
            backend.stopAll(); c.stopMaintenance(); host.stop()
            let deadline = Date().addingTimeInterval(5)
            while processes.contains(where: { !$0.hasExited }), Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
            print("DONE \(code == 0 ? "PASS" : "FAIL") at \(elapsed())"); fflush(stdout)
            exit(code)
        }
        func wait(_ what: String, seconds: TimeInterval, lead: () -> String? = { nil }, _ done: () async -> Bool) async {
            let deadline = Date().addingTimeInterval(seconds)
            while !(await done()) {
                guard Date() < deadline else {
                    print("TIMEOUT \(what) after \(elapsed())\nLAST TERMINAL TEXT:\n\(tail(lead()))")
                    print("MOVES " + (c.state.goalMoves ?? []).map { "\($0.id.prefix(8)) \($0.role.rawValue) \($0.stage.rawValue) error=\($0.error ?? "-")" }.joined(separator: "; "))
                    print("PROGRESS " + mover.progress.values.map { "\($0.status) error=\($0.error ?? "-")" }.joined(separator: "; "))
                    await shutdown(1)
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            step(what)
        }
        var failures = 0
        func check(_ what: String, _ ok: Bool) { print((ok ? "PASS " : "FAIL ") + what); fflush(stdout); if !ok { failures += 1 } }
        await wait("connected to ymuxd", seconds: 60) { host.link == .connected && host.hello?.supports(.goalMove) == true }
        print("HOST \(host.hello?.hostName ?? "-") ymux \(host.hello?.ymuxVersion ?? "-")")

        let stateFile = root.appendingPathComponent("probe-state.json")
        struct State: Codable { var goalID: String; var leadID: String; var leadThread: String; var word: String }

        // Counts the Claude processes that run a conversation, sampled all along: a goal must
        // never run on both hosts, so the lead's thread never has two.
        final class Sampler: @unchecked Sendable {
            var peak: [String: Int] = [:]
            func count(_ thread: String) -> Int {
                let process = Process(); let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/bin/ps"); process.arguments = ["-axo", "pid=,ppid=,command="]; process.standardOutput = pipe
                try? process.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
                let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.contains("claude") && $0.contains(thread) && !$0.contains("ps -axo") }
                if lines.count > 1 { print("SAMPLE \(Date()) \(lines.count) processes:\n" + lines.map { "  " + String($0.prefix(160)) }.joined(separator: "\n")); fflush(stdout) }
                return lines.count
            }
        }
        let sampler = Sampler()
        func sample(_ thread: String) -> Task<Void, Never> {
            Task.detached {
                while !Task.isCancelled {
                    let n = sampler.count(thread)
                    if n > (sampler.peak[thread] ?? 0) { sampler.peak[thread] = n }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
        }
        func lastLeadPost(_ goalID: String, on view: WorkspaceView, after: Date) -> String? {
            let goal = view.state.goals?.first { $0.id == goalID }
            return goal?.ledgerEntries?.last { $0.authorID == goal?.managerID && $0.createdAt > after }?.body
        }

        switch phase {
        case "all":
            await wait("Claude models loaded", seconds: 90) { c.availableModelChoices.contains { $0.provider == .claude } }
            let haikus = c.availableModelChoices.filter { $0.provider == .claude && $0.model.contains("haiku") }
            guard let haiku = haikus.min(by: { $0.effort.count < $1.effort.count }) else { print("FAIL no Claude Haiku"); await shutdown(1) }
            print("MODEL \(haiku.id)")
            // The code: an origin both hosts can reach, the Mac's checkout with an uncommitted change,
            // and a clone of the same repository on the other host.
            let origin = root.appendingPathComponent("origin.git")
            if !FileManager.default.fileExists(atPath: origin.path) {
                _ = try GoalMoveGit.run(root.path, ["init", "--bare", "-q", "-b", "main", origin.path])
                _ = try GoalMoveGit.run(root.path, ["clone", "-q", origin.path, checkout.path])
                try "line one\n".write(to: checkout.appendingPathComponent("story.txt"), atomically: true, encoding: .utf8)
                try ".env\n".write(to: checkout.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
                _ = try GoalMoveGit.run(checkout.path, ["add", "-A"]); _ = try GoalMoveGit.run(checkout.path, ["commit", "-q", "-m", "start"], environment: GoalMoveGit.identity)
                _ = try GoalMoveGit.run(checkout.path, ["push", "-q", "origin", "main"])
                _ = try GoalMoveGit.run(checkout.path, ["checkout", "-q", "-b", "move-check"])
                try "line one\nline two (uncommitted)\n".write(to: checkout.appendingPathComponent("story.txt"), atomically: true, encoding: .utf8)
                try "SECRET=1\n".write(to: checkout.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
                _ = try GoalMoveGit.run(root.path, ["clone", "-q", origin.path, coderHome.appendingPathComponent("git/repo-clone").path])
            }
            let word = "PELICAN-" + String(UUID().uuidString.prefix(4))
            c.discoverProjects()
            let goal = try c.createGoal(title: "Move check", detail: """
                This is a check that a goal can move between hosts. Do exactly this, nothing else: \
                1. Remember this secret word for later: \(word). Don't write it in the discussion or in any file. \
                2. Start one worker with ymux_start_worker on the same model (\(haiku.model), effort \(haiku.effort)) whose only task is to reply with the text WORKER_OK and end. \
                3. When its report arrives, call ymux_update_goal on this goal with ledger_message "READY", work_state "human" and human_actions ["Ask me the secret word"]. \
                Don't read files, run commands or start other workers. Later the user will ask you questions: answer them in the discussion with ymux_update_goal's ledger_message, in one line.
                """, projectIDs: c.projects.prefix(1).map(\.id), modelChoice: haiku)
            if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }) { c.state.goals?[i].artifacts = [GoalArtifact(title: "Checkout", worktree: checkout.path)]; try c.persist() }
            print("GOAL \(goal.id)")
            func lead() -> String? { c.state.goals?.first { $0.id == goal.id }.map(\.managerID).flatMap { $0.isEmpty ? nil : $0 } }
            func ready() -> Bool { c.goalLedger(goal.id).contains { $0.body.contains("READY") && $0.authorID == lead() } && c.goalWorkers(goal.id).contains { !$0.archived } }
            // Haiku sometimes takes its first reconciliation for "nothing to do": then the user asks.
            let deadline = Date().addingTimeInterval(150)
            while !ready(), Date() < deadline { try? await Task.sleep(nanoseconds: 500_000_000) }
            if !ready() {
                print("NUDGE the lead hasn't done the steps yet; asking as the user")
                try? c.sendGoalMessage(goal.id, text: "Please do the three steps in the goal's description now: remember the word, start the worker, and post READY when its report arrives.")
            }
            await wait("lead posted READY with a worker", seconds: 450, lead: lead) { ready() }
            await wait("the goal's agents are idle", seconds: 180, lead: lead) {
                c.goalCanvasSessions(goal.id).allSatisfy { $0.activeTurn == nil && $0.activity == "Idle" }
            }
            let leadID = lead()!, leadThread = c.state.sessions.first { $0.id == leadID }!.threadID
            let worker = c.goalWorkers(goal.id).first!
            print("LEAD \(leadID) thread \(leadThread); WORKER \(worker.id) thread \(worker.threadID)")
            try JSONEncoder().encode(State(goalID: goal.id, leadID: leadID, leadThread: leadThread, word: word)).write(to: stateFile)
            let sampling = sample(leadThread)

            // 1. To ymuxd.
            let (preflight, probe) = try await mover.preflight(localGoal: goal.id, to: host)
            print("PREFLIGHT goals=\(preflight.goalTitles.count) agents=\(preflight.sessionCount) running=\(preflight.running.count) checkouts=\(preflight.checkouts.map { "\($0.path) uncommitted=\($0.uncommitted) ignored=\($0.ignored)" }) clones=\(probe.repositories) blockers=\(preflight.blockers)")
            let out = try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: preflight.checkouts.map(\.repository).filter { probe.repositories[$0] == nil })
            var seen: [String] = []
            await wait("moved to ymuxd and started there", seconds: 300) {
                if let status = mover.progress[out]?.status, seen.last != status { seen.append(status); print("  progress: \(status)") }
                return c.goalMove(out)?.peerActivated == true
            }
            let stub = c.state.goals!.first { $0.id == goal.id }!
            check("the Mac keeps a done stub marked moved", stub.status == "done" && stub.move?.stage == .moved)
            check("the Mac's agents are archived and stopped", c.state.sessions.filter { [leadID, worker.id].contains($0.id) }.allSatisfy { $0.archived && !backend.isRunning($0.id) })
            await wait("the Mac sees the goal on ymuxd", seconds: 30) { host.view.state.goals?.first { $0.id == goal.id }.map { $0.move == nil && $0.status == "active" } == true }
            check("the lead and the worker are on ymuxd, unarchived", host.view.state.sessions.filter { [leadID, worker.id].contains($0.id) && !$0.archived }.count == 2)
            let remoteCheckout = coderHome.appendingPathComponent("git/repo").path
            check("the checkout's uncommitted change arrived", (try? String(contentsOfFile: remoteCheckout + "/story.txt", encoding: .utf8)) == "line one\nline two (uncommitted)\n")
            check("on its branch, uncommitted", (try? GoalMoveGit.run(remoteCheckout, ["symbolic-ref", "--short", "HEAD"])) == "move-check" && ((try? GoalMoveGit.run(remoteCheckout, ["status", "--porcelain"])) ?? "").contains("story.txt"))
            check("the ignored .env stayed on the Mac", !FileManager.default.fileExists(atPath: remoteCheckout + "/.env"))
            let remoteProject = coderHome.appendingPathComponent("ymuxd/projects/Alpha").path
            let remoteTranscript = c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(GoalMoveGit.realPath(remoteProject))).appendingPathComponent(leadThread + ".jsonl")
            check("the lead's transcript is in ymuxd's folder for it", FileManager.default.fileExists(atPath: remoteTranscript.path))
            await wait("the lead's move turn on ymuxd is over", seconds: 300) {
                host.view.state.goals?.first { $0.id == goal.id }?.reviewState == "none" &&
                    host.view.state.sessions.first { $0.id == leadID }.map { $0.activeTurn == nil && $0.activity == "Idle" } == true
            }
            // As if ymuxd were another machine: the Mac's copy of the conversation goes away, and
            // ymuxd restarts, so the lead's next turn starts Claude again from the moved transcript.
            let macTranscript = c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(GoalMoveGit.realPath(project.path))).appendingPathComponent(leadThread + ".jsonl")
            check("the Mac's own transcript of the lead put aside", (try? FileManager.default.moveItem(at: macTranscript, to: root.appendingPathComponent("mac-transcript-aside.jsonl"))) != nil)
            let stop = Process(); stop.executableURL = URL(fileURLWithPath: ymuxd); stop.arguments = ["stop"]
            stop.environment = ProcessInfo.processInfo.environment.merging(["YMUXD_DATA": coderHome.path + "/ymuxd"]) { $1 }
            try stop.run(); stop.waitUntilExit()
            print("STOPPED ymuxd (status \(stop.terminationStatus))")
            await wait("reconnected to the restarted ymuxd", seconds: 90) { host.link == .connected && host.hello != nil }
            await wait("the lead is idle after the restart", seconds: 120) { host.view.state.sessions.first { $0.id == leadID }.map { $0.activeTurn == nil } == true }
            let askedThere = Date()
            try host.postGoalLedgerReply(goal.id, text: "What was the secret word I gave you at the start? Answer with ymux_update_goal's ledger_message, in one line.")
            await wait("the lead on ymuxd answered", seconds: 300) { lastLeadPost(goal.id, on: host.view, after: askedThere) != nil && host.view.state.sessions.first { $0.id == leadID }?.activeTurn == nil }
            let thereAnswer = lastLeadPost(goal.id, on: host.view, after: askedThere) ?? ""
            print("ANSWER ON YMUXD: \(thereAnswer)")
            check("the lead remembers on ymuxd (same conversation)", thereAnswer.contains(word))

            // 2. Back to the Mac.
            let (back, _) = try await mover.preflight(remoteGoal: goal.id, on: host)
            check("the Mac's own stub doesn't block the way back", back.blockers.isEmpty)
            let home = try mover.moveToLocal(goal.id, host: host, interrupt: false, fullRepositories: [])
            seen = []
            await wait("moved back to the Mac and started", seconds: 300) {
                if let status = mover.progress[home]?.status, seen.last != status { seen.append(status); print("  progress: \(status)") }
                return c.goalMove(home)?.stage == .active && mover.progress[home] == nil
            }
            let local = c.state.goals!.first { $0.id == goal.id }!
            check("active on the Mac again", local.status == "active" && local.move == nil)
            await wait("ymuxd keeps a moved stub", seconds: 30) { host.view.state.goals?.first { $0.id == goal.id }?.move?.stage == .moved }
            let marked = local.ledgerEntries?.first { $0.body.hasPrefix("What was the secret word") }
            check("the question asked on ymuxd is marked as written there", marked?.authorID.hasPrefix("host:") == true && marked?.author == "You (on Coder sim)")
            check("the lead's own posts stay the lead's", local.ledgerEntries?.contains { $0.body.contains("READY") && $0.authorID == leadID } == true)
            let macCopy = c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(GoalMoveGit.realPath(project.path))).appendingPathComponent(leadThread + ".jsonl")
            check("the lead's transcript came back to the Mac's folder for it", ((try? String(contentsOf: macCopy, encoding: .utf8)) ?? "").contains("secret word I gave you"))
            await wait("the lead's move turn on the Mac is over", seconds: 300, lead: { leadID }) {
                c.state.sessions.first { $0.id == leadID }.map { $0.activeTurn == nil && $0.activity == "Idle" } == true
            }
            let askedHere = Date()
            try c.sendGoalMessage(goal.id, text: "Back on the Mac: what was the secret word, and on which host were you just now? Answer in one line.")
            await wait("the lead on the Mac answered", seconds: 300, lead: { leadID }) { lastLeadPost(goal.id, on: c.view, after: askedHere) != nil }
            let hereAnswer = lastLeadPost(goal.id, on: c.view, after: askedHere) ?? ""
            print("ANSWER ON THE MAC: \(hereAnswer)")
            check("the lead remembers on the Mac too", hereAnswer.contains(word))
            await wait("the lead is idle", seconds: 300, lead: { leadID }) { c.state.sessions.first { $0.id == leadID }.map { $0.activeTurn == nil && $0.activity == "Idle" } == true }

            // 3. ymuxd dies during a move.
            let third = try mover.moveToRemote(goal.id, host: host, interrupt: true, fullRepositories: [])
            await wait("ymuxd is receiving the package", seconds: 120) { (try? await host.client.moveStatus(third))?.stage == .receiving }
            let pidText = (try? String(contentsOfFile: coderHome.path + "/ymuxd/ymuxd.pid", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let pid = Int32(pidText) { kill(pid, SIGKILL); print("KILLED ymuxd \(pid) at stage \(c.goalMove(third)?.stage.rawValue ?? "-")") }
            await wait("the move finished after ymuxd came back", seconds: 300) { c.goalMove(third)?.peerActivated == true }
            await wait("the lead runs on ymuxd", seconds: 60) { host.view.state.goals?.first { $0.id == goal.id }.map { $0.move == nil && $0.status == "active" } == true }
            check("after the kill, the goal is on ymuxd and the Mac's copy is a stub", c.state.goals!.first { $0.id == goal.id }?.move?.stage == .moved)
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            sampling.cancel()
            print("PEAK CLAUDE PROCESSES FOR THE LEAD'S CONVERSATION: \(sampler.peak[leadThread] ?? 0)")
            check("the lead's conversation never ran on both hosts", (sampler.peak[leadThread] ?? 0) <= 1)
            await shutdown(failures == 0 ? 0 : 1)

        case "die":
            let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: stateFile))
            await wait("the goal is idle on ymuxd", seconds: 300) { host.view.state.sessions.first { $0.id == state.leadID }.map { $0.activeTurn == nil && $0.activity == "Idle" } == true }
            mover.haltBeforeHandover = true
            let id = try mover.moveToLocal(state.goalID, host: host, interrupt: true, fullRepositories: [])
            print("MOVE \(id)")
            await wait("imported on the Mac, before the handover", seconds: 300) { c.goalMove(id)?.stage == .imported && mover.progress[id] == nil }
            check("ymuxd still owns it (packed, not committed)", (try? await host.client.moveStatus(id))?.stage == .packed)
            check("the Mac's copy is inert", c.state.goals!.first { $0.id == state.goalID }?.move?.stage == .arriving && !c.goalIsEffectivelyActive(c.state.goals!.first { $0.id == state.goalID }!))
            print("DYING with the Mac's record imported"); fflush(stdout)
            kill(getpid(), SIGKILL)

        case "resume":
            let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: stateFile))
            let id = (c.state.goalMoves ?? []).last { $0.role == .target }!.id
            print("RESUMING \(id) at \(c.goalMove(id)?.stage.rawValue ?? "-")")
            check("after the crash the Mac's copy is still inert", c.state.goals!.first { $0.id == state.goalID }?.move?.stage == .arriving)
            let sampling = sample(state.leadThread)
            mover.resumeAll()
            await wait("finished after the Mac restarted", seconds: 300) { c.goalMove(id)?.stage == .active && mover.progress[id] == nil }
            check("active on the Mac", c.state.goals!.first { $0.id == state.goalID }.map { $0.move == nil && $0.status == "active" } == true)
            await wait("ymuxd's copy is a moved stub", seconds: 30) { host.view.state.goals?.first { $0.id == state.goalID }?.move?.stage == .moved }
            let asked = Date()
            await wait("the lead's move turn is over", seconds: 300, lead: { state.leadID }) { c.state.sessions.first { $0.id == state.leadID }.map { $0.activeTurn == nil && $0.activity == "Idle" } == true }
            try c.sendGoalMessage(state.goalID, text: "One more time: what was the secret word? One line.")
            await wait("the lead answered", seconds: 300, lead: { state.leadID }) { lastLeadPost(state.goalID, on: c.view, after: asked) != nil }
            let answer = lastLeadPost(state.goalID, on: c.view, after: asked) ?? ""
            print("ANSWER AFTER THE CRASH: \(answer)")
            check("the lead remembers after the Mac crashed mid-move", answer.contains(state.word))
            sampling.cancel()
            print("PEAK CLAUDE PROCESSES FOR THE LEAD'S CONVERSATION: \(sampler.peak[state.leadThread] ?? 0)")
            check("never on both hosts", (sampler.peak[state.leadThread] ?? 0) <= 1)
            await shutdown(failures == 0 ? 0 : 1)
        default:
            print("FAIL unknown phase \(phase)"); await shutdown(2)
        }
    }
}


extension Probe {
    /// `--goal-move-fixture DIR --ymuxd PATH` (#307): Dev data for the move screenshots
    /// (`YMUX_CAPTURE_MOVE`): a goal with a Claude Haiku lead and a worker, a discussion, a git
    /// checkout with an uncommitted change and ignored files, and a remote host "Coder sim" that
    /// is a local ymuxd with its own data and home under DIR. Prints the data directory.
    @MainActor static func goalMoveFixture() throws {
        let args = CommandLine.arguments
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let dir = value("--goal-move-fixture"), dir.hasPrefix("/private/tmp/"), let ymuxd = value("--ymuxd") else { print("FAIL --goal-move-fixture DIR (under /private/tmp) --ymuxd PATH"); exit(2) }
        let root = URL(fileURLWithPath: dir), fm = FileManager.default
        let project = root.appendingPathComponent("projects/Release notes"), home = root.appendingPathComponent("home")
        let checkout = home.appendingPathComponent("git/notes-site"), origin = root.appendingPathComponent("origin/notes-site.git")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        try "Agents working on the release notes keep them short.\n".write(to: project.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try "# Release notes\n\nShip the 2.4 notes.\n".write(to: project.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
        _ = try GoalMoveGit.run(root.path, ["init", "--bare", "-q", "-b", "main", origin.path])
        _ = try GoalMoveGit.run(root.path, ["clone", "-q", origin.path, checkout.path])
        try "# 2.4\n\n- Faster sync\n".write(to: checkout.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)
        try ".env\nnode_modules/\n.build/\n".write(to: checkout.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        _ = try GoalMoveGit.run(checkout.path, ["add", "-A"]); _ = try GoalMoveGit.run(checkout.path, ["commit", "-q", "-m", "Start 2.4 notes"], environment: GoalMoveGit.identity)
        _ = try GoalMoveGit.run(checkout.path, ["push", "-q", "origin", "main"])
        _ = try GoalMoveGit.run(checkout.path, ["checkout", "-q", "-b", "notes-2.4"])
        try "# 2.4\n\n- Faster sync\n- Goals move between hosts\n".write(to: checkout.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)
        try "Draft intro\n".write(to: checkout.appendingPathComponent("intro.md"), atomically: true, encoding: .utf8)
        try "TOKEN=local\n".write(to: checkout.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: checkout.appendingPathComponent("node_modules/left-pad"), withIntermediateDirectories: true)
        try "{}".write(to: checkout.appendingPathComponent("node_modules/left-pad/package.json"), atomically: true, encoding: .utf8)

        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
        c.discoverProjects()
        let haiku = ModelChoice(provider: .claude, model: "claude-haiku-4-5-20251001", effort: "")
        guard let projectID = c.projects.first?.id else { print("FAIL no project in \(project.path)"); exit(1) }
        let goal = try c.createGoal(title: "Ship the 2.4 release notes", detail: "Draft the 2.4 release notes from the merged pull requests and the changelog, then ask me to review them.",
                                    projectIDs: [projectID], workState: .human, humanAction: "Review the draft in CHANGELOG.md")
        var lead = Session(projectID: projectID, title: "Lead: 2.4 release notes", workspace: projectID, manager: true)
        lead.threadID = UUID().uuidString.lowercased(); lead.modelChoice = haiku; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1; lead.threadStartedAt = Date()
        var worker = Session(projectID: projectID, title: "Draft the changelog", workspace: projectID)
        worker.threadID = UUID().uuidString.lowercased(); worker.modelChoice = haiku; worker.goalID = goal.id; worker.parentID = lead.id
        worker.x = 520; worker.y = 220
        c.state.sessions += [lead, worker]
        let i = c.state.goals!.firstIndex { $0.id == goal.id }!
        c.state.goals![i].managerID = lead.id; c.state.goals![i].coordinatorGeneration = 1; c.state.goals![i].ownerModelChoice = haiku
        c.state.goals![i].artifacts = [GoalArtifact(title: "notes-site checkout", worktree: checkout.path, detail: "Branch notes-2.4")]
        c.state.goals![i].ledgerEntries! += [
            GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "Mention that goals can now move to the Coder workspace.", createdAt: Date().addingTimeInterval(-3600)),
            GoalLedgerEntry(author: lead.title, authorID: lead.id, kind: "message", body: "Drafted the first two entries in `CHANGELOG.md` on branch `notes-2.4` (uncommitted). The worker is collecting the merged pull requests.", createdAt: Date().addingTimeInterval(-1800)),
        ]
        c.state.settings.remoteHosts = [RemoteHostConfig(id: "coder-sim", name: "Coder sim",
            command: "YMUXD_DATA='\(root.path)/coder/ymuxd' YMUXD_HOST_NAME=coder-sim YMUX_MOVE_HOME='\(root.path)/coder' '\(ymuxd)' connect")]
        try c.persist("fixture.goal_move")
        print(root.appendingPathComponent("data").path)
    }
}
