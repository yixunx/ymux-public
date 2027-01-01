import XCTest
@testable import YmuxCore
import YmuxProtocol

/// Moving a goal between hosts (#307; docs/goal-handover.md): the state machine on both
/// sides, the package and its import, path remapping, the untrusted-origin downgrade, a
/// crash or lost connection at each step, and an older host's refusal. A "Mac" and a
/// "server" coordinator over `MemoryPipe`, each with its own home folder; on macOS and Linux.
@MainActor final class GoalMoveTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    struct Side { let c: Coordinator; let home: URL; let projects: URL }
    private func side(_ name: String, root: URL) throws -> Side {
        let home = root.appendingPathComponent(name)
        let projects = home.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let c = try Coordinator(directory: home.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects()
        c.moveHome = home; c.codexHomeOverride = home.appendingPathComponent(".codex"); c.claudeProjectsDirectory = home.appendingPathComponent(".claude/projects")
        c.moveStopPoll = 20_000_000
        c.terminalEnvironment = [:] // Keep the test hosts off the real login shell’s GIT_ROOT.
        return Side(c: c, home: home, projects: projects)
    }
    struct World { let mac: Side; let server: Side; let service: HostService; let link: Link; let root: URL }
    private func world(serverMoves: Bool = true) throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-move-" + UUID().uuidString)
        roots.append(root)
        let mac = try side("mac", root: root), server = try side("server", root: root)
        server.c.trustsMovedGoals = true
        let service = HostService(model: server.c, hostName: "coder", ymuxVersion: "9.9.9")
        service.acceptsMoves = serverMoves
        return World(mac: mac, server: server, service: service, link: Link(), root: root)
    }
    @MainActor final class Link {
        var pipes: [MemoryPipe] = []
        func connector(_ service: HostService) -> @Sendable (String) throws -> RemoteLink {
            { [self] _ in
                try MainActor.assumeIsolated {
                    let pipe = MemoryPipe(); pipes.append(pipe)
                    service.serve(pipe.host, caller: .human(via: "test"))
                    return RemoteLink(connection: pipe.client, stop: { pipe.client.close() }, diagnostics: { "" })
                }
            }
        }
        func cut() { for pipe in pipes { pipe.client.close(); pipe.host.close() }; pipes = [] }
    }
    private func connect(_ w: World) async -> RemoteHost {
        let host = RemoteHost(config: RemoteHostConfig(id: "coder-host", name: "Coder", command: "coder ssh ws -- ymuxd connect"), cacheDirectory: nil,
                              baseSettings: { Settings() }, connector: w.link.connector(w.service))
        host.start()
        await eventually("connected") { host.link == .connected && host.hello != nil }
        return host
    }
    private func mover(_ w: World, _ host: RemoteHost) -> GoalMover {
        let mover = GoalMover(local: w.mac.c, localName: "Studio", hosts: { [host] })
        mover.poll = 20_000_000
        return mover
    }
    private func eventually(_ what: String, seconds: Double = 20, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if await condition() { return }; try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Timed out waiting: " + what)
    }

    /// A goal with a lead, a worker, a subgoal, a reply, an inbox message and a pasted image, in project Alpha.
    @discardableResult private func goal(on s: Side, project name: String = "Alpha", provider: AgentProvider = .codex) throws -> (goal: Goal, lead: Session, worker: Session, sub: Goal) {
        let project = s.projects.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try "Agents of \(name)\n".write(to: project.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try "# \(name)\n".write(to: project.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
        s.c.discoverProjects()
        let c = s.c
        var goal = try c.createGoal(title: "Ship it", detail: "Ship the thing", projectIDs: [project.path])
        var lead = Session(projectID: project.path, title: "Lead", workspace: project.path, manager: true)
        lead.threadID = "lead-thread"; lead.modelChoice = ModelChoice(provider: provider, model: provider == .claude ? "haiku" : "gpt", effort: "low")
        lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1; lead.threadStartedAt = Date()
        var worker = Session(projectID: project.path, title: "Worker", workspace: project.path)
        worker.threadID = "worker-thread"; worker.goalID = goal.id; worker.parentID = lead.id; worker.modelChoice = lead.modelChoice
        let i = c.state.goals!.firstIndex { $0.id == goal.id }!
        c.state.goals![i].managerID = lead.id; c.state.goals![i].coordinatorGeneration = 1
        c.state.sessions += [lead, worker]
        try c.persist()
        var sub = Goal(managerID: "", title: "Subgoal")
        sub.parentGoalID = goal.id; sub.projectIDs = [project.path]
        c.state.goals!.append(sub)
        try c.sendGoalMessage(goal.id, text: "Please hurry")
        _ = try LedgerAttachments.storePNG(Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), directory: c.goalLedgerURL(goal.id)!.deletingLastPathComponent(), namespace: goal.id)
        try c.persist()
        goal = c.state.goals!.first { $0.id == goal.id }!
        return (goal, c.state.sessions.first { $0.id == lead.id }!, worker, sub)
    }

    // MARK: Pure parts

    func testPathMappingTakesTheLongestFolderThatHoldsThePath() {
        var mapping = Coordinator.MoveMapping()
        mapping.projects["/Users/a/notes/Alpha"] = "/home/b/projects/Alpha"
        mapping.checkouts["/Users/a/notes/Alpha/code"] = "/home/b/git/code"
        XCTAssertEqual(mapping.map("/Users/a/notes/Alpha"), "/home/b/projects/Alpha")
        XCTAssertEqual(mapping.map("/Users/a/notes/Alpha/docs/x.md"), "/home/b/projects/Alpha/docs/x.md")
        XCTAssertEqual(mapping.map("/Users/a/notes/Alpha/code/src"), "/home/b/git/code/src")
        XCTAssertNil(mapping.map("/Users/a/notes/AlphaBeta"))
        XCTAssertNil(mapping.map("/tmp"))
    }
    func testClaudeFolderNamesAndRepositoryURLs() {
        XCTAssertEqual(GoalMovePackage.claudeFolderName("/Users/me/Notes/_Projects_/active/48_ymux"), "-Users-me-Notes--Projects--active-48-ymux")
        XCTAssertEqual(GoalMovePackage.claudeFolderName("/home/coder/a.b"), "-home-coder-a-b")
        XCTAssertTrue(GoalMoveGit.sameRepository("git@github.com:yixunx/ymux.git", "https://github.com/yixunx/ymux"))
        XCTAssertTrue(GoalMoveGit.sameRepository("ssh://git@github.com/yixunx/ymux.git/", "github.com/YixunX/ymux"))
        XCTAssertFalse(GoalMoveGit.sameRepository("git@github.com:yixunx/ymux.git", "git@github.com:yixunx/other.git"))
        XCTAssertFalse(GoalMoveGit.sameRepository("", ""))
    }
    func testPackagePathsMustStayInsideThePackage() {
        for bad in ["", "/etc/passwd", "../x", "a/../../x", "a//b", "a/./b", "a\\b"] { XCTAssertFalse(HostAPI.MoveFile.isSafePath(bad), bad) }
        for good in ["manifest.json", "ledger/assets/x/y.png", "checkouts/0.bundle"] { XCTAssertTrue(HostAPI.MoveFile.isSafePath(good), good) }
    }
    func testEntriesFromAServerAreMarkedUnlessThisMacHadThem() {
        let known = GoalLedgerEntry(id: "a", author: "You", authorID: "human", kind: "reply", body: "Mine")
        let changed = GoalLedgerEntry(id: "b", author: "You", authorID: "human", kind: "reply", body: "Edited there")
        let new = GoalLedgerEntry(id: "c", author: "You", authorID: "human", kind: "reply", body: "Written there")
        let agent = GoalLedgerEntry(id: "d", author: "Lead", authorID: "lead", kind: "message", body: "Done")
        var before = changed; before.body = "Original"
        let marked = Coordinator.markEntries([known, changed, new, agent], from: "Coder", hostID: "H", known: [known, before])
        XCTAssertEqual(marked[0], known)
        XCTAssertEqual(marked[1].authorID, "host:H"); XCTAssertEqual(marked[1].author, "You (on Coder)")
        XCTAssertEqual(marked[2].authorID, "host:H")
        XCTAssertEqual(marked[3], agent)
    }

    // MARK: The freeze

    func testALeavingGoalStartsNothingAndRefusesTheUsersChanges() async throws {
        let w = try world()
        let (goal, lead, worker, sub) = try goal(on: w.mac)
        // A turn still running holds the move at "stopping".
        let i = w.mac.c.state.sessions.firstIndex { $0.id == worker.id }!
        w.mac.c.state.sessions[i].activeTurn = "t1"; w.mac.c.state.sessions[i].activity = "Running"
        let status = try w.mac.c.beginGoalMove(goal.id, moveID: UUID().uuidString, peerHostID: "h", peerName: "Coder", interrupt: false)
        XCTAssertEqual(status.stage, .stopping)
        XCTAssertEqual(w.mac.c.state.goals!.first { $0.id == sub.id }?.move?.stage, .leaving, "the whole tree is frozen")
        XCTAssertFalse(w.mac.c.goalIsEffectivelyActive(w.mac.c.state.goals!.first { $0.id == goal.id }!))
        XCTAssertFalse(w.mac.c.goalIsEffectivelyActive(w.mac.c.state.goals!.first { $0.id == sub.id }!))
        XCTAssertThrowsError(try w.mac.c.sendGoalMessage(goal.id, text: "More")) { XCTAssertTrue($0.localizedDescription.contains("moving to Coder")) }
        XCTAssertThrowsError(try w.mac.c.setGoalStatus(goal.id, status: "done"))
        do { try await w.mac.c.send(lead.id, text: "Go", caller: "goal-review"); XCTFail("sent") } catch { XCTAssertTrue(error is GoalMoving) }
        XCTAssertThrowsError(try w.mac.c.sendMessage(from: worker.id, to: lead.id, text: "hi"))
        await eventually("it waits for the worker") { w.mac.c.goalMove(status.moveID)?.waitingFor.contains { $0.contains("Worker") } == true }
        XCTAssertEqual(w.mac.c.goalMove(status.moveID)?.stage, .stopping)
        // Once the turn ends, it packs.
        let j = w.mac.c.state.sessions.firstIndex { $0.id == worker.id }!
        w.mac.c.state.sessions[j].activeTurn = nil; w.mac.c.state.sessions[j].activity = "Idle"
        await eventually("packed") { w.mac.c.goalMove(status.moveID)?.stage == .packed }
        // Cancelling unfreezes it.
        try w.mac.c.cancelGoalMove(status.moveID)
        XCTAssertNil(w.mac.c.state.goals!.first { $0.id == goal.id }?.move)
        XCTAssertTrue(w.mac.c.goalIsEffectivelyActive(w.mac.c.state.goals!.first { $0.id == goal.id }!))
        try w.mac.c.sendGoalMessage(goal.id, text: "Back to work")
    }

    func testUnknownDeliveriesStopTheMoveUntilTheUserDecides() async throws {
        let w = try world()
        let (goal, _, worker, _) = try goal(on: w.mac)
        let i = w.mac.c.state.sessions.firstIndex { $0.id == worker.id }!
        w.mac.c.state.sessions[i].activity = "Unknown"; w.mac.c.state.sessions[i].lastOutcome = "Outcome unknown after quit"
        let id = UUID().uuidString
        try w.mac.c.beginGoalMove(goal.id, moveID: id, peerHostID: "h", peerName: "Coder", interrupt: false)
        await eventually("asks") { w.mac.c.goalMove(id)?.stage == .needsDecision }
        XCTAssertTrue(w.mac.c.goalMove(id)?.decision?.first?.contains("Worker") == true)
        _ = try w.mac.c.decideGoalMove(id, proceed: true, interrupt: nil)
        await eventually("packed after Move Anyway") { w.mac.c.goalMove(id)?.stage == .packed }
        XCTAssertFalse(try w.mac.c.readManifest(id).unknown.isEmpty, "the target's lead hears about it")
    }

    // MARK: Moving

    func testFinishedLeadMovesItsConversationAndStaysArchivedUntilReopen() async throws {
        let w = try world()
        let (goal, lead, _, sub) = try goal(on: w.mac, provider: .claude)
        let folder = w.mac.c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(lead.workspace))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "history".write(to: folder.appendingPathComponent("lead-thread.jsonl"), atomically: true, encoding: .utf8)
        try w.mac.c.setGoalStatus(sub.id, status: "done")
        try w.mac.c.setGoalStatus(goal.id, status: "done")
        XCTAssertTrue(w.mac.c.view.session(lead.id)!.archived)
        let host = await connect(w); defer { host.stop() }
        let mover = mover(w, host)
        let move = try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: [])
        await eventually("moved") { w.mac.c.goalMove(move)?.peerActivated == true }
        let c = w.server.c
        let moved = try XCTUnwrap(c.view.session(lead.id))
        XCTAssertTrue(moved.archived)
        let target = c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(GoalMoveGit.realPath(moved.workspace)))
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("lead-thread.jsonl"), encoding: .utf8), "history")
        try c.setGoalStatus(goal.id, status: "active")
        XCTAssertEqual(c.goalOwner(try XCTUnwrap(c.view.goal(goal.id)))?.threadID, "lead-thread")
    }

    func testAGoalMovesToTheServerWithItsAgentsInboxFilesCodeAndConversation() async throws {
        let w = try world()
        let (goal, lead, worker, sub) = try goal(on: w.mac, provider: .claude)
        // Claude's native transcript on the Mac.
        let macFolder = w.mac.c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(lead.workspace))
        try FileManager.default.createDirectory(at: macFolder.appendingPathComponent("lead-thread/subagents"), withIntermediateDirectories: true)
        try #"{"type":"user","message":"remember 42"}"#.write(to: macFolder.appendingPathComponent("lead-thread.jsonl"), atomically: true, encoding: .utf8)
        try "sub".write(to: macFolder.appendingPathComponent("lead-thread/subagents/a.jsonl"), atomically: true, encoding: .utf8)
        // A checkout with uncommitted, untracked and ignored files, cloned from a shared origin.
        let origin = w.root.appendingPathComponent("origin.git")
        _ = try GoalMoveGit.run(w.root.path, ["init", "--bare", "-q", "-b", "main", origin.path])
        let checkout = w.mac.home.appendingPathComponent("git/repo")
        _ = try GoalMoveGit.run(w.root.path, ["clone", "-q", origin.path, checkout.path])
        try "one\n".write(to: checkout.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "build/\n".write(to: checkout.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        _ = try GoalMoveGit.run(checkout.path, ["add", "-A"]); _ = try GoalMoveGit.run(checkout.path, ["commit", "-q", "-m", "first"], environment: GoalMoveGit.identity)
        _ = try GoalMoveGit.run(checkout.path, ["push", "-q", "origin", "main"])
        _ = try GoalMoveGit.run(checkout.path, ["checkout", "-q", "-b", "feature"])
        try "one\ntwo\n".write(to: checkout.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "new\n".write(to: checkout.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("build"), withIntermediateDirectories: true)
        try "junk".write(to: checkout.appendingPathComponent("build/out"), atomically: true, encoding: .utf8)
        let gi = w.mac.c.state.goals!.firstIndex { $0.id == goal.id }!
        // A finished worktree and link keep their finished time through the move (#316).
        let finishedAt = Date(timeIntervalSince1970: 1_800_000_000)
        var code = GoalArtifact(title: "Code", worktree: checkout.path); code.finishedAt = finishedAt
        var issue = GoalArtifact(title: "Issue", url: "https://github.com/o/r/issues/1"); issue.finishedAt = finishedAt
        w.mac.c.state.goals![gi].artifacts = [code, issue, GoalArtifact(title: "Current", url: "https://github.com/o/r/issues/2")]
        try w.mac.c.persist()
        // The server already has a clone of the same repository.
        _ = try GoalMoveGit.run(w.root.path, ["clone", "-q", origin.path, w.server.home.appendingPathComponent("git/repo-main").path])

        let host = await connect(w); defer { host.stop() }
        XCTAssertEqual(host.hello?.supports(.goalMove), true)
        let mover = mover(w, host)
        let (preflight, probe) = try await mover.preflight(localGoal: goal.id, to: host)
        XCTAssertEqual(preflight.blockers, [])
        XCTAssertEqual(preflight.goalTitles.count, 2)
        XCTAssertEqual(preflight.checkouts.first?.uncommitted, 2)
        XCTAssertEqual(preflight.checkouts.first?.ignored, ["build/"])
        XCTAssertEqual(probe.repositories.count, 1, "the server has the repository")
        let moveID = try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: [])
        await eventually("moved and started") { w.mac.c.goalMove(moveID)?.peerActivated == true }

        // The Mac keeps a done stub that says where the goal went.
        let stub = w.mac.c.state.goals!.first { $0.id == goal.id }!
        XCTAssertEqual(stub.move?.stage, .moved); XCTAssertEqual(stub.move?.peerName, "Coder"); XCTAssertEqual(stub.status, "done")
        XCTAssertEqual(w.mac.c.state.goals!.first { $0.id == sub.id }?.move?.stage, .moved)
        XCTAssertTrue(w.mac.c.state.sessions.filter { [lead.id, worker.id].contains($0.id) }.allSatisfy(\.archived))
        XCTAssertFalse((w.mac.c.state.supervisorUpdates ?? []).contains { $0.managerID == lead.id }, "the inbox moved")
        // The server has it, the same IDs, started.
        let moved = w.server.c.state.goals!.first { $0.id == goal.id }!
        XCTAssertNil(moved.move); XCTAssertEqual(moved.status, "active")
        XCTAssertTrue(w.server.c.goalIsEffectivelyActive(moved))
        let alpha = w.server.projects.appendingPathComponent("Alpha").path
        XCTAssertEqual(moved.projectIDs, [alpha])
        XCTAssertEqual(moved.ledgerEntries?.last?.body, "Moved here from Studio.")
        XCTAssertTrue(moved.ledgerEntries!.contains { $0.authorID == "human" && $0.body == "Please hurry" }, "a server trusts the Mac's entries")
        let serverLead = w.server.c.state.sessions.first { $0.id == lead.id }!
        XCTAssertFalse(serverLead.archived); XCTAssertEqual(serverLead.threadID, "lead-thread"); XCTAssertEqual(serverLead.workspace, alpha)
        XCTAssertTrue(serverLead.handoffContext?.contains("moved this goal and its agents from Studio") == true)
        XCTAssertTrue((w.server.c.state.supervisorUpdates ?? []).contains { $0.managerID == lead.id && $0.sourceID == "human" && $0.detail == "Please hurry" })
        XCTAssertEqual(w.server.c.state.sessions.first { $0.id == worker.id }?.archived, false)
        // Files: notes, the discussion's image, Claude's transcript in the new folder's place.
        XCTAssertEqual(try String(contentsOfFile: alpha + "/AGENTS.md", encoding: .utf8), "Agents of Alpha\n")
        let assets = try FileManager.default.contentsOfDirectory(atPath: alpha + "/_ymux/goals/assets/" + goal.id)
        XCTAssertEqual(assets.count, 1)
        let serverFolder = w.server.c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(GoalMoveGit.realPath(alpha)))
        XCTAssertEqual(try String(contentsOf: serverFolder.appendingPathComponent("lead-thread.jsonl"), encoding: .utf8), #"{"type":"user","message":"remember 42"}"#)
        XCTAssertTrue(FileManager.default.fileExists(atPath: serverFolder.appendingPathComponent("lead-thread/subagents/a.jsonl").path))
        // Code: a worktree of the server's clone on the same branch, with the changes uncommitted again.
        let artifact = try XCTUnwrap(moved.artifacts?.first?.worktree)
        XCTAssertEqual(artifact, w.server.home.appendingPathComponent("git/repo").path)
        XCTAssertEqual(moved.artifacts?.map(\.finishedAt), [finishedAt, finishedAt, nil], "the finished flag travels with the goal")
        XCTAssertEqual(try String(contentsOfFile: artifact + "/a.txt", encoding: .utf8), "one\ntwo\n")
        XCTAssertEqual(try String(contentsOfFile: artifact + "/b.txt", encoding: .utf8), "new\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifact + "/build/out"), "ignored files stay")
        XCTAssertEqual(try GoalMoveGit.run(artifact, ["symbolic-ref", "--short", "HEAD"]), "feature")
        XCTAssertEqual(try GoalMoveGit.run(artifact, ["status", "--porcelain"]).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.sorted(), ["?? b.txt", "M a.txt"])
        XCTAssertTrue(serverLead.handoffContext?.contains("with its uncommitted changes restored") == true)
        // The source's checkout is as it was.
        XCTAssertEqual(try GoalMoveGit.run(checkout.path, ["symbolic-ref", "--short", "HEAD"]), "feature")
        XCTAssertEqual(try GoalMoveGit.run(checkout.path, ["status", "--porcelain"]).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.sorted(), ["?? b.txt", "M a.txt"])
        // The Mac's sidebar shows the server's copy, not the stub.
        await eventually("the Mac sees the server's copy, started") { host.view.state.goals?.first { $0.id == goal.id }.map { $0.status == "active" && $0.move == nil } == true }
        let owned = HostNavigation.ownedGoalIDs(local: w.mac.c.view, remotes: [.init(hostID: host.config.id, name: "Coder", view: host.view)])
        XCTAssertTrue(owned[host.config.id]?.contains(goal.id) == true)
        await eventually("the move's progress is gone") { mover.progress[moveID] == nil }
    }

    func testAGoalComesBackFromTheServerMarkedAsWrittenThere() async throws {
        let w = try world()
        let (goal, lead, _, _) = try goal(on: w.mac)
        // A request about a denied call that the user just allowed (#477).
        var link = DeniedCallLink(id: "D-1"); link.delivery = .waiting; link.attempts = 1
        let g = w.mac.c.state.goals!.firstIndex { $0.id == goal.id }!, s = w.mac.c.state.sessions.firstIndex { $0.id == lead.id }!
        w.mac.c.state.goals![g].humanActions = ["Push it"]; w.mac.c.state.goals![g].deniedCallLinks = ["Push it": link]
        w.mac.c.state.sessions[s].deniedCalls = [DeniedCall(id: "D-1", threadID: lead.threadID, call: #"{"tool":"Bash","input":{"command":"git push"}}"#, reason: "", deniedAt: Date())]
        let host = await connect(w); defer { host.stop() }
        let mover = mover(w, host)
        let out = try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: [])
        await eventually("on the server") { w.mac.c.goalMove(out)?.peerActivated == true }
        // The server believes the Mac about what was denied. The message that waited went nowhere.
        let onServer = w.server.c.state.goals!.first { $0.id == goal.id }?.deniedCallLinks?["Push it"]
        XCTAssertEqual(onServer?.delivery, .failed); XCTAssertEqual(onServer?.attempts, 1)
        XCTAssertEqual(w.server.c.state.sessions.first { $0.id == lead.id }?.deniedCalls?.map(\.id), ["D-1"])
        // On the server the user writes again, and a forged "user" message waits in the lead's inbox.
        try w.server.c.sendGoalMessage(goal.id, text: "Written on the server")
        await eventually("the Mac sees it") { host.view.state.goals?.first { $0.id == goal.id }?.ledgerEntries?.contains { $0.body == "Written on the server" } == true }
        let (preflight, _) = try await mover.preflight(remoteGoal: goal.id, on: host)
        XCTAssertEqual(preflight.blockers, [], "the Mac's own stub doesn't block it coming back")
        let back = try mover.moveToLocal(goal.id, host: host, interrupt: false, fullRepositories: [])
        await eventually("back on the Mac") { w.mac.c.goalMove(back)?.stage == .active && mover.progress[back] == nil }
        let home = w.mac.c.state.goals!.first { $0.id == goal.id }!
        XCTAssertNil(home.move); XCTAssertEqual(home.status, "active")
        // The Mac takes no record of a denial from a server: it's an ordinary request here.
        XCTAssertEqual(home.humanActions, ["Push it"]); XCTAssertNil(home.deniedCallLinks)
        XCTAssertNil(w.mac.c.state.sessions.first { $0.id == lead.id }?.deniedCalls)
        let entries = home.ledgerEntries!
        XCTAssertEqual(entries.first { $0.body == "Please hurry" }?.authorID, "human", "the Mac had this one before it left")
        let there = try XCTUnwrap(entries.first { $0.body == "Written on the server" })
        XCTAssertEqual(there.authorID, "host:" + w.service.hostID); XCTAssertEqual(there.author, "You (on Coder)")
        let inbox = (w.mac.c.state.supervisorUpdates ?? []).filter { $0.managerID == lead.id }
        XCTAssertFalse(inbox.isEmpty)
        XCTAssertTrue(inbox.allSatisfy { !$0.isUserOrigin }, "user feedback from a server is agent evidence on the Mac")
        XCTAssertTrue(inbox.contains { $0.detail.contains("Written on the server") && $0.detail.hasPrefix("[Moved with the goal from Coder") })
        // The server keeps its own stub; the sessions run on the Mac again, unarchived.
        XCTAssertEqual(w.server.c.state.goals!.first { $0.id == goal.id }?.move?.stage, .moved)
        XCTAssertEqual(w.mac.c.state.sessions.first { $0.id == lead.id }?.archived, false)
        XCTAssertEqual(w.mac.c.state.sessions.filter { $0.id == lead.id }.count, 1)
        XCTAssertEqual(w.mac.c.state.goalOrder?.filter { $0 == goal.id }.count, 1)
    }

    // MARK: Crashes and lost connections

    /// The connection drops after the target imported but before the source heard back: the
    /// target's copy stays inert, and a new driver (as after the Mac restarted) finishes it.
    func testALostAcknowledgementIsResumedFromBothRecords() async throws {
        let w = try world()
        let (goal, _, _, _) = try goal(on: w.mac)
        let host = await connect(w); defer { host.stop() }
        let first = mover(w, host)
        first.haltBeforeHandover = true // Hold the state we are about to crash in; don't race a completed handover.
        let moveID = try first.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: [])
        await eventually("imported on the server") { w.server.c.goalMove(moveID)?.stage == .imported }
        // "Crash": the driver stops before it commits.
        if w.mac.c.goalMove(moveID)?.stage != .committed { first.stopDriving(moveID) }
        let stage = w.mac.c.goalMove(moveID)?.stage
        if stage == .packed {
            let inert = w.server.c.state.goals!.first { $0.id == goal.id }!
            XCTAssertEqual(inert.move?.stage, .arriving)
            XCTAssertFalse(w.server.c.goalIsEffectivelyActive(inert), "the target starts nothing before the handover")
            XCTAssertTrue(w.server.c.state.sessions.filter { w.server.c.goalMove(moveID)!.sessionIDs.contains($0.id) }.allSatisfy(\.archived))
            XCTAssertEqual(w.mac.c.state.goals!.first { $0.id == goal.id }?.move?.stage, .leaving, "the source still owns it")
        }
        let second = mover(w, host)
        second.resumeAll()
        await eventually("finished") { w.mac.c.goalMove(moveID)?.peerActivated == true }
        XCTAssertNil(w.server.c.state.goals!.first { $0.id == goal.id }?.move)
        XCTAssertEqual(w.mac.c.state.goals!.first { $0.id == goal.id }?.move?.stage, .moved)
    }

    /// Before the handover the source owns the goal: cancelling unfreezes it there and the
    /// target discards its inert copy. After the handover nothing cancels it.
    func testCancelBeforeTheHandoverAndNotAfter() async throws {
        let w = try world()
        let (goal, lead, _, _) = try goal(on: w.mac)
        // The Mac packs and the server imports, but the Mac never commits.
        let moveID = UUID().uuidString
        try w.mac.c.beginGoalMove(goal.id, moveID: moveID, peerHostID: "coder-host", peerName: "Coder", interrupt: false)
        await eventually("packed") { w.mac.c.goalMove(moveID)?.stage == .packed }
        let move = w.mac.c.goalMove(moveID)!
        try w.server.c.offerGoalMove(HostAPI.MoveOffer(moveID: moveID, peerHostID: "mac", peerName: "Studio", files: move.files!, digest: move.digest!))
        for file in move.files! {
            let chunk = try w.mac.c.readGoalMoveFile(moveID, path: file.path, offset: 0)
            _ = try w.server.c.writeGoalMoveFile(chunk)
        }
        try await w.server.c.importGoalMove(moveID)
        XCTAssertEqual(w.server.c.state.goals!.first { $0.id == goal.id }?.move?.stage, .arriving)
        XCTAssertThrowsError(try w.server.c.sendGoalMessage(goal.id, text: "early"))
        // Cancel on both.
        try w.mac.c.cancelGoalMove(moveID)
        try w.server.c.cancelGoalMove(moveID)
        XCTAssertNil(w.mac.c.state.goals!.first { $0.id == goal.id }?.move)
        XCTAssertFalse(w.server.c.state.goals!.contains { $0.id == goal.id }, "the inert copy is gone")
        XCTAssertFalse(w.server.c.state.sessions.contains { $0.id == lead.id })
        XCTAssertThrowsError(try w.mac.c.commitGoalMove(moveID, digest: move.digest!), "a cancelled move can't be handed over")
        XCTAssertThrowsError(try w.server.c.activateGoalMove(moveID))

        // A second move goes through the handover; then neither side cancels.
        let again = UUID().uuidString
        try w.mac.c.beginGoalMove(goal.id, moveID: again, peerHostID: "coder-host", peerName: "Coder", interrupt: false)
        await eventually("packed") { w.mac.c.goalMove(again)?.stage == .packed }
        let packed = w.mac.c.goalMove(again)!
        try w.server.c.offerGoalMove(HostAPI.MoveOffer(moveID: again, peerHostID: "mac", peerName: "Studio", files: packed.files!, digest: packed.digest!))
        for file in packed.files! { _ = try w.server.c.writeGoalMoveFile(try w.mac.c.readGoalMoveFile(again, path: file.path, offset: 0)) }
        try await w.server.c.importGoalMove(again)
        XCTAssertThrowsError(try w.mac.c.commitGoalMove(again, digest: "other"), "the digest ties the commit to the import")
        try w.mac.c.commitGoalMove(again, digest: packed.digest!)
        XCTAssertThrowsError(try w.mac.c.cancelGoalMove(again))
        // Crash after the handover, before the target heard: it activates when told, any number of times.
        XCTAssertEqual(try w.server.c.activateGoalMove(again).stage, .active)
        XCTAssertEqual(try w.server.c.activateGoalMove(again).stage, .active)
        XCTAssertThrowsError(try w.server.c.cancelGoalMove(again))
        XCTAssertEqual(w.server.c.state.goals!.filter { $0.id == goal.id }.count, 1)
    }

    /// A target without a clone of the repository makes one from the moved history, at the
    /// checkout's own place, on its branch, with origin pointing where the source's did.
    func testATargetWithoutACloneGetsOneFromTheMovedHistory() async throws {
        let w = try world()
        let (goal, _, _, _) = try goal(on: w.mac)
        let origin = w.root.appendingPathComponent("origin.git")
        _ = try GoalMoveGit.run(w.root.path, ["init", "--bare", "-q", "-b", "main", origin.path])
        let checkout = w.mac.home.appendingPathComponent("git/site")
        _ = try GoalMoveGit.run(w.root.path, ["clone", "-q", origin.path, checkout.path])
        try "a\n".write(to: checkout.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try GoalMoveGit.run(checkout.path, ["add", "-A"]); _ = try GoalMoveGit.run(checkout.path, ["commit", "-q", "-m", "one"], environment: GoalMoveGit.identity)
        _ = try GoalMoveGit.run(checkout.path, ["checkout", "-q", "-b", "work"])
        try "a\nb\n".write(to: checkout.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: checkout.appendingPathComponent("a.txt").deletingLastPathComponent().appendingPathComponent("a.txt"))
        try "c\n".write(to: checkout.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
        let i = w.mac.c.state.goals!.firstIndex { $0.id == goal.id }!
        w.mac.c.state.goals![i].artifacts = [GoalArtifact(title: "Site", worktree: checkout.path)]
        try w.mac.c.persist()
        let host = await connect(w); defer { host.stop() }
        let mover = mover(w, host)
        let (_, probe) = try await mover.preflight(localGoal: goal.id, to: host)
        XCTAssertTrue(probe.repositories.isEmpty)
        let moveID = try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: [origin.path])
        await eventually("moved") { w.mac.c.goalMove(moveID)?.peerActivated == true }
        let moved = try XCTUnwrap(w.server.c.state.goals!.first { $0.id == goal.id }?.artifacts?.first?.worktree)
        XCTAssertEqual(moved, w.server.home.appendingPathComponent("git/site").path)
        XCTAssertEqual(try GoalMoveGit.run(moved, ["symbolic-ref", "--short", "HEAD"]), "work")
        XCTAssertEqual(try GoalMoveGit.run(moved, ["remote", "get-url", "origin"]), origin.path)
        XCTAssertEqual(try GoalMoveGit.run(moved, ["status", "--porcelain"]).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.sorted(), ["?? c.txt", "D a.txt"])
        XCTAssertTrue(w.server.c.state.sessions.contains { $0.handoffContext?.contains("made one at \(moved)") == true })
    }

    func testRepositoryFoldersUseLoginGitRootAndDeduplicateInPriorityOrder() throws {
        let w = try world()
        let home = w.mac.home, git = home.appendingPathComponent("git")
        let custom = w.root.appendingPathComponent("Mounted Git"), link = w.root.appendingPathComponent("alias")
        let fm = FileManager.default
        try fm.createDirectory(at: custom, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: custom)
        XCTAssertEqual(w.mac.c.moveRepositoryRoots(gitRoot: git.path).first, git.path)
        XCTAssertEqual(w.mac.c.moveRepositoryRoots(gitRoot: git.path).count, 8)
        XCTAssertEqual(w.mac.c.moveRepositoryRoots(gitRoot: custom.path).prefix(2), [custom.path, git.path])
        w.mac.c.state.settings.repositoryFolders = [custom.path + "/.", link.path, "~/git", git.path]
        XCTAssertEqual(w.mac.c.moveRepositoryRoots(gitRoot: w.root.path), [custom.path, git.path])
        w.mac.c.moveRepositoryFolderOverrides = ["~/src"]
        XCTAssertEqual(w.mac.c.moveRepositoryRoots(gitRoot: custom.path), [home.appendingPathComponent("src").path])
        w.mac.c.moveRepositoryFolderOverrides = []
        XCTAssertEqual(w.mac.c.moveRepositoryRoots(gitRoot: custom.path).first, custom.path)
    }

    private func partialMoveFixture(_ w: World) throws -> (goal: Goal, source: URL, origin: String, oldBlob: String) {
        let (goal, _, _, _) = try goal(on: w.server)
        let bare = w.root.appendingPathComponent("origin.git")
        let origin = "file://" + bare.path
        let seed = w.root.appendingPathComponent("seed")
        let source = w.server.home.appendingPathComponent("git/source-checkout")
        _ = try GoalMoveGit.run(w.root.path, ["init", "--bare", "-q", "-b", "main", bare.path])
        _ = try GoalMoveGit.run(bare.path, ["config", "uploadpack.allowFilter", "true"])
        _ = try GoalMoveGit.run(bare.path, ["config", "uploadpack.allowAnySHA1InWant", "true"])
        _ = try GoalMoveGit.run(w.root.path, ["clone", "-q", origin, seed.path])
        for content in ["historical contents\n", "current contents\n"] {
            try content.write(to: seed.appendingPathComponent("tracked"), atomically: true, encoding: .utf8)
            _ = try GoalMoveGit.run(seed.path, ["add", "tracked"])
            _ = try GoalMoveGit.run(seed.path, ["commit", "-qm", content], environment: GoalMoveGit.identity)
        }
        _ = try GoalMoveGit.run(seed.path, ["push", "-q", "origin", "main"])
        _ = try GoalMoveGit.run(w.root.path, ["clone", "-q", "--filter=blob:none", origin, source.path])
        let oldBlob = try GoalMoveGit.run(seed.path, ["rev-parse", "HEAD^:tracked"])
        XCTAssertTrue(try GoalMoveGit.run(source.path, ["rev-list", "--objects", "--missing=print", "HEAD"]).contains("?" + oldBlob))
        XCTAssertTrue(GoalMoveGit.isPartialClone(source.path))
        let i = try XCTUnwrap(w.server.c.state.goals?.firstIndex(where: { $0.id == goal.id }))
        w.server.c.state.goals?[i].artifacts = [GoalArtifact(title: "Source checkout", worktree: source.path)]
        try w.server.c.persist()
        return (goal, source, origin, oldBlob)
    }

    func testPartialCloneMovesToExistingCloneUnderNondefaultGitRootWithoutContactingOrigin() async throws {
        let w = try world(), fixture = try partialMoveFixture(w)
        let root = w.root.appendingPathComponent("volume/git"), existing = root.appendingPathComponent("nested/clone")
        _ = try GoalMoveGit.run(w.root.path, ["clone", "-q", fixture.origin, existing.path])
        _ = try GoalMoveGit.run(w.root.path, ["clone", "-q", fixture.origin, w.mac.home.appendingPathComponent("git/other-clone").path])
        try FileManager.default.moveItem(atPath: String(fixture.origin.dropFirst("file://".count)), toPath: w.root.appendingPathComponent("offline.git").path)
        w.mac.c.terminalEnvironment = ["GIT_ROOT": root.path]

        let host = await connect(w); defer { host.stop() }
        let mover = mover(w, host)
        let (preflight, probe) = try await mover.preflight(remoteGoal: fixture.goal.id, on: host)
        XCTAssertEqual(preflight.blockers, [])
        XCTAssertEqual(probe.repositoryFolders?.first, root.path)
        XCTAssertEqual(probe.repositories[fixture.origin].map(GoalMoveGit.realPath), GoalMoveGit.realPath(existing.path))
        XCTAssertEqual(probe.clonePaths, [:])
        let moveID = try mover.moveToLocal(fixture.goal.id, host: host, interrupt: false, fullRepositories: probe.fullRepositories(for: preflight.checkouts))
        await eventually("moved using the configured clone") { w.mac.c.goalMove(moveID)?.stage == .active }
        let moved = try XCTUnwrap(w.mac.c.state.goals?.first(where: { $0.id == fixture.goal.id })?.artifacts?.first?.worktree)
        let common = try GoalMoveGit.run(moved, ["rev-parse", "--path-format=absolute", "--git-common-dir"])
        XCTAssertEqual(common, GoalMoveGit.realPath(existing.path) + "/.git")
        XCTAssertTrue(w.server.c.goalMove(moveID)?.files?.allSatisfy { !$0.path.hasSuffix(".bundle") } == true)
        var isDirectory: ObjCBool = true
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved + "/.git", isDirectory: &isDirectory))
        XCTAssertFalse(isDirectory.boolValue, "the moved checkout is a linked worktree")
    }

    func testMissingCloneUsesTargetOriginAndTransfersOnlyUnpushedChanges() async throws {
        for unpushed in [false, true] {
            let w = try world(), fixture = try partialMoveFixture(w)
            let root = w.root.appendingPathComponent("custom Git")
            w.mac.c.state.settings.repositoryFolders = [root.path]
            if unpushed {
                try "not pushed\n".write(to: fixture.source.appendingPathComponent("new"), atomically: true, encoding: .utf8)
                _ = try GoalMoveGit.run(fixture.source.path, ["add", "new"])
                _ = try GoalMoveGit.run(fixture.source.path, ["commit", "-qm", "local"], environment: GoalMoveGit.identity)
                try "still uncommitted\n".write(to: fixture.source.appendingPathComponent("tracked"), atomically: true, encoding: .utf8)
            }
            let second = w.server.home.appendingPathComponent("git/second-checkout")
            _ = try GoalMoveGit.run(fixture.source.path, ["worktree", "add", "--detach", second.path, "HEAD"])
            let i = try XCTUnwrap(w.server.c.state.goals?.firstIndex(where: { $0.id == fixture.goal.id }))
            w.server.c.state.goals?[i].artifacts?.append(GoalArtifact(title: "Second checkout", worktree: second.path))
            try w.server.c.persist()
            let host = await connect(w); defer { host.stop() }
            let mover = mover(w, host)
            let (preflight, probe) = try await mover.preflight(remoteGoal: fixture.goal.id, on: host)
            let clone = root.appendingPathComponent("origin")
            XCTAssertEqual(preflight.blockers, [])
            XCTAssertEqual(probe.repositories, [:])
            XCTAssertEqual(probe.clonePaths, [fixture.origin: clone.path])
            XCTAssertFalse(FileManager.default.fileExists(atPath: clone.path), "preflight is read-only")
            XCTAssertEqual(probe.fullRepositories(for: preflight.checkouts), [])
            let moveID = try mover.moveToLocal(fixture.goal.id, host: host, interrupt: false, fullRepositories: [])
            await eventually("moved with an origin clone") { w.mac.c.goalMove(moveID)?.stage == .active }
            let artifacts = try XCTUnwrap(w.mac.c.state.goals?.first(where: { $0.id == fixture.goal.id })?.artifacts)
            XCTAssertEqual(artifacts.count, 2)
            for artifact in artifacts {
                let moved = try XCTUnwrap(artifact.worktree)
                XCTAssertEqual(try GoalMoveGit.run(moved, ["rev-parse", "--path-format=absolute", "--git-common-dir"]), GoalMoveGit.realPath(clone.path) + "/.git")
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["origin"])
            let packages = try XCTUnwrap(w.server.c.goalMove(moveID)?.files?.filter { $0.path.hasSuffix(".bundle") })
            XCTAssertEqual(packages.count, unpushed ? 2 : 0)
            if unpushed {
                let folder = w.server.c.moveFolder(moveID).appendingPathComponent("package")
                let bundle = folder.appendingPathComponent(packages[0].path)
                let check = try GoalMoveGit.run(clone.path, ["bundle", "verify", bundle.path])
                XCTAssertTrue(check.contains("requires this ref"))
                let moved = try XCTUnwrap(artifacts.first?.worktree)
                XCTAssertEqual(try GoalMoveGit.run(moved, ["status", "--porcelain"]), "M tracked")
                XCTAssertEqual(try String(contentsOfFile: moved + "/new", encoding: .utf8), "not pushed\n")
            }
            XCTAssertTrue(try GoalMoveGit.run(fixture.source.path, ["rev-list", "--objects", "--missing=print", "HEAD"]).contains("?" + fixture.oldBlob))
        }
    }

    func testPartialCloneThatNeedsAFullBundleIsBlockedBeforeSourceFreezes() async throws {
        let w = try world(), fixture = try partialMoveFixture(w)
        let targetRoot = w.root.appendingPathComponent("searched")
        w.mac.c.state.settings.repositoryFolders = [targetRoot.path]
        try FileManager.default.moveItem(atPath: String(fixture.origin.dropFirst("file://".count)), toPath: w.root.appendingPathComponent("offline.git").path)

        let host = await connect(w); defer { host.stop() }
        let mover = mover(w, host)
        let (preflight, probe) = try await mover.preflight(remoteGoal: fixture.goal.id, on: host)
        XCTAssertEqual(probe.repositoryFolders, [targetRoot.path])
        XCTAssertEqual(probe.clonePaths, [:])
        let full = probe.fullRepositories(for: preflight.checkouts)
        XCTAssertEqual(full, [fixture.origin])
        let blocker = try XCTUnwrap(preflight.blockers.first)
        XCTAssertTrue(blocker.contains("partial clone") && blocker.contains("full Git bundle"))
        let moveID = UUID().uuidString
        do {
            _ = try await host.client.moveBegin(HostAPI.MoveBegin(moveID: moveID, goalID: fixture.goal.id, peerHostID: "test-mac", peerName: "Test Mac", interrupt: false, fullRepositories: full))
            XCTFail("The source accepted a move that requires a full bundle from a partial clone")
        } catch { XCTAssertTrue(error.localizedDescription.contains("partial clone"), String(describing: error)) }
        XCTAssertNil(w.server.c.goalMove(moveID))
        XCTAssertNil(w.server.c.state.goals?.first(where: { $0.id == fixture.goal.id })?.move)
    }

    func testBundleCreationCannotLazyFetchMissingBlobsFromAFilePromisor() throws {
        let w = try world(), fixture = try partialMoveFixture(w)
        let bundle = w.root.appendingPathComponent("full.bundle")
        XCTAssertThrowsError(try GoalMoveGit.createBundle(fixture.source.path, at: bundle, ref: "HEAD", base: nil)) { error in
            XCTAssertTrue(error.localizedDescription.contains(fixture.oldBlob), error.localizedDescription)
        }
        XCTAssertTrue(try GoalMoveGit.run(fixture.source.path, ["rev-list", "--objects", "--missing=print", "HEAD"]).contains("?" + fixture.oldBlob))
        _ = try GoalMoveGit.run(fixture.source.path, ["bundle", "create", bundle.path, "HEAD"])
        XCTAssertFalse(try GoalMoveGit.run(fixture.source.path, ["rev-list", "--objects", "--missing=print", "HEAD"]).contains("?" + fixture.oldBlob),
                       "Without the guard, bundle creation would have fetched the missing blob")
    }

    func testLegacyPartialCloneExtensionIsDetected() throws {
        let w = try world(), fixture = try partialMoveFixture(w)
        _ = try GoalMoveGit.run(fixture.source.path, ["config", "--unset", "remote.origin.partialclonefilter"])
        _ = try GoalMoveGit.run(fixture.source.path, ["config", "--unset", "remote.origin.promisor"])
        _ = try GoalMoveGit.run(fixture.source.path, ["config", "extensions.partialclone", "origin"])
        XCTAssertTrue(GoalMoveGit.inspect(fixture.source.path).partialClone == true)
    }

    func testOriginCloneFailureReportsTargetPathAndCleansUpStaging() throws {
        let w = try world(), fixture = try partialMoveFixture(w)
        let root = w.root.appendingPathComponent("custom")
        let roots = [root.path]
        XCTAssertEqual(GoalMoveGit.probeOrigin(fixture.origin, roots: roots, environment: [:]), root.appendingPathComponent("origin").path)
        try FileManager.default.moveItem(atPath: String(fixture.origin.dropFirst("file://".count)), toPath: w.root.appendingPathComponent("offline.git").path)
        XCTAssertThrowsError(try GoalMoveGit.cloneOrigin(fixture.origin, roots: roots, environment: [:])) { error in
            XCTAssertTrue(error.localizedDescription.contains("target couldn't clone from origin") && error.localizedDescription.contains(root.path))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    /// A repeated or out-of-order chunk can't corrupt a file, and a damaged file is refused.
    func testChunksAreCheckedBeforeTheImport() async throws {
        let w = try world()
        let (goal, _, _, _) = try goal(on: w.mac)
        let moveID = UUID().uuidString
        try w.mac.c.beginGoalMove(goal.id, moveID: moveID, peerHostID: "h", peerName: "Coder", interrupt: false)
        await eventually("packed") { w.mac.c.goalMove(moveID)?.stage == .packed }
        let move = w.mac.c.goalMove(moveID)!
        try w.server.c.offerGoalMove(HostAPI.MoveOffer(moveID: moveID, peerHostID: "mac", peerName: "Studio", files: move.files!, digest: move.digest!))
        let manifest = move.files!.first { $0.path == "manifest.json" }!
        let chunk = try w.mac.c.readGoalMoveFile(moveID, path: manifest.path, offset: 0)
        XCTAssertThrowsError(try w.server.c.writeGoalMoveFile(HostAPI.MoveChunk(moveID: moveID, path: manifest.path, offset: 10, data: chunk.data.prefix(5))), "out of order")
        XCTAssertThrowsError(try w.server.c.writeGoalMoveFile(HostAPI.MoveChunk(moveID: moveID, path: "../escape", offset: 0, data: Data("x".utf8))))
        _ = try w.server.c.writeGoalMoveFile(chunk); _ = try w.server.c.writeGoalMoveFile(chunk)
        var damaged = chunk; damaged.data[0] ^= 0xff
        for file in move.files! where file.path != manifest.path { _ = try w.server.c.writeGoalMoveFile(try w.mac.c.readGoalMoveFile(moveID, path: file.path, offset: 0)) }
        _ = try w.server.c.writeGoalMoveFile(damaged)
        do { try await w.server.c.importGoalMove(moveID); XCTFail("imported a damaged package") } catch { XCTAssertTrue(error.localizedDescription.contains("damaged")) }
        XCTAssertEqual(w.server.c.goalMove(moveID)?.stage, .receiving)
        _ = try w.server.c.writeGoalMoveFile(chunk)
        try await w.server.c.importGoalMove(moveID)
        XCTAssertEqual(w.server.c.goalMove(moveID)?.stage, .imported)
    }

    /// The server dies after the Mac committed but before it activated: on reconnect the Mac
    /// activates it; the goal never runs on both.
    func testTheTargetStartsOnlyAfterTheSourceHandsOver() async throws {
        let w = try world()
        let (goal, _, _, _) = try goal(on: w.mac)
        let host = await connect(w); defer { host.stop() }
        let mover = mover(w, host)
        let moveID = try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: [])
        await eventually("committed") { w.mac.c.goalMove(moveID)?.stage == .committed }
        w.link.cut()
        // Whatever happened after the commit, the Mac's stub is done and the server's copy
        // is either inert or started, never both running.
        for c in [w.mac.c, w.server.c] {
            let g = c.state.goals!.first { $0.id == goal.id }!
            XCTAssertFalse(c === w.mac.c && c.goalIsEffectivelyActive(g))
        }
        await eventually("reconnected and activated") { w.mac.c.goalMove(moveID)?.peerActivated == true }
        XCTAssertTrue(w.server.c.goalIsEffectivelyActive(w.server.c.state.goals!.first { $0.id == goal.id }!))
    }

    // MARK: Older hosts

    func testAHostWithoutMovesIsRefusedBeforeAnythingFreezes() async throws {
        let w = try world(serverMoves: false)
        let (goal, _, _, _) = try goal(on: w.mac)
        let host = await connect(w); defer { host.stop() }
        XCTAssertEqual(host.hello?.supports(.goalMove), false)
        let mover = mover(w, host)
        XCTAssertThrowsError(try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: [])) { XCTAssertTrue($0.localizedDescription.contains("Update ymuxd")) }
        do { _ = try await mover.preflight(localGoal: goal.id, to: host); XCTFail("preflight") } catch {}
        XCTAssertNil(w.mac.c.state.goals!.first { $0.id == goal.id }?.move, "nothing froze")
        XCTAssertTrue((w.mac.c.state.goalMoves ?? []).isEmpty)
        // A call that reaches it anyway does nothing there.
        do { _ = try await host.client.moveStatus(UUID().uuidString); XCTFail("answered") } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "rejected") }
    }

    func testAnOlderProtocolConnectionGetsUnknownMethod() async throws {
        let w = try world()
        let pipe = MemoryPipe(); pipes.append(pipe)
        w.service.serve(pipe.host, caller: .human(via: "test"))
        let phone = HostClient()
        try await phone.connect(pipe.client)
        do { _ = try await phone.moveStatus(UUID().uuidString); XCTFail("answered") } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "unknown_method") }
    }

    func testOnlyATopLevelGoalWithItsOwnLeadMoves() async throws {
        let w = try world()
        let (goal, _, _, sub) = try goal(on: w.mac)
        let subPreflight = await w.mac.c.movePreflight(sub.id)
        XCTAssertFalse(subPreflight.blockers.isEmpty)
        XCTAssertThrowsError(try w.mac.c.beginGoalMove(sub.id, moveID: UUID().uuidString, peerHostID: "h", peerName: "Coder", interrupt: false))
        let i = w.mac.c.state.goals!.firstIndex { $0.id == goal.id }!
        var manager = Session(projectID: w.mac.projects.path, title: "Goal manager", workspace: w.mac.projects.path, manager: true); manager.threadID = "m"
        w.mac.c.state.sessions.append(manager)
        w.mac.c.state.goals![i].managerID = manager.id
        let preflight = await w.mac.c.movePreflight(goal.id)
        XCTAssertTrue(preflight.blockers.contains { $0.contains("led by the goal manager") })
    }
}

extension GoalMoveTests {
    /// Fixtures retain native entry formats from both supported Pi generations.
    private func piHistory(_ thread: String, cwd: String, system: Bool) throws -> Data {
        var rows: [Object] = [["type": "session", "version": 3, "id": thread, "timestamp": "2026-11-17T12:34:56.789Z", "cwd": cwd],
            ["type": "message", "id": "u", "parentId": NSNull(), "message": ["role": "user", "content": "remember pi-move-344"]],
            ["type": "message", "id": "discarded", "parentId": "u", "message": ["role": "assistant", "content": [["type": "text", "text": "discarded fork"]]]]]
        if system { rows.append(["type": "message", "id": "system", "parentId": "u", "message": ["role": "system", "content": "private system prompt"]]) }
        rows.append(["type": "message", "id": "a", "parentId": system ? "system" : "u", "message": ["role": "assistant", "content": [["type": "thinking", "thinking": "private reasoning"], ["type": "text", "text": "remembered"]]]])
        var data = Data(); for row in rows { data.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])); data.append(10) }; return data
    }
    private func preparePi(_ w: World, system: Bool) throws -> (Goal, Session, Data) {
        for side in [w.mac, w.server] {
            side.c.terminalEnvironment = ["PI_CODING_AGENT_DIR": side.home.appendingPathComponent("pi").path]
            side.c.busy = true // Test move persistence without starting an agent process.
        }
        let (goal, lead, _, _) = try goal(on: w.mac, provider: .pi)
        let i = w.mac.c.state.sessions.firstIndex { $0.id == lead.id }!
        let thread = UUID().uuidString.lowercased(); w.mac.c.state.sessions[i].threadID = thread
        let session = w.mac.c.state.sessions[i]
        let data = try piHistory(thread, cwd: GoalMoveGit.realPath(session.workspace), system: system)
        let folder = w.mac.c.piSessionLocation.folder(cwd: session.workspace)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent(try PiNativeSession.fileName(data, threadID: thread)))
        try w.mac.c.persist()
        return (goal, session, data)
    }
    func testPiNativeFolderEncodingAndActiveBranchForBothFormats() throws {
        XCTAssertEqual(PiNativeSession.folderName("/Users/a.b/space here/x:y"), "--Users-a.b-space here-x-y--")
        XCTAssertEqual(PiNativeSession.folderName("C:\\work\\repo"), "--C--work-repo--")
        let flat = PiNativeSession.location(environment: ["PI_CODING_AGENT_SESSION_DIR": "/custom"], home: "/home/test")
        XCTAssertEqual(flat.folder(cwd: "/anywhere").path, "/custom")
        for system in [false, true] {
            let thread = UUID().uuidString.lowercased(), data = try piHistory(thread, cwd: "/old", system: system)
            let changed = try PiNativeSession.moved(data, threadID: thread, cwd: "/new")
            XCTAssertEqual(string(try PiNativeSession.header(changed, threadID: thread)["cwd"]), "/new")
            XCTAssertEqual(data.split(separator: 10).dropFirst(), changed.split(separator: 10).dropFirst())
            let checkpoint = jsonText(try PiNativeSession.checkpoint(data, threadID: thread))
            XCTAssertTrue(checkpoint.contains("pi-move-344")); XCTAssertTrue(checkpoint.contains("remembered"))
            for excluded in ["discarded fork", "private system prompt", "private reasoning"] { XCTAssertFalse(checkpoint.contains(excluded)) }
            XCTAssertThrowsError(try PiNativeSession.header(data, threadID: UUID().uuidString))
        }
    }
    func testPiNativeHistoryMovesBothWaysWithCwdRewriteOnBothFormats() async throws {
        for system in [false, true] {
            let w = try world(), (goal, lead, original) = try preparePi(w, system: system)
            let host = await connect(w); defer { host.stop() }
            let mover = mover(w, host)
            let out = try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: [])
            await eventually("Pi native history on server") { w.mac.c.goalMove(out)?.peerActivated == true }
            let there = try XCTUnwrap(w.server.c.state.sessions.first { $0.id == lead.id })
            XCTAssertEqual(there.threadID, lead.threadID)
            let file = try XCTUnwrap(there.piSessionFile)
            let data = try Data(contentsOf: URL(fileURLWithPath: file))
            XCTAssertEqual(string(try PiNativeSession.header(data, threadID: lead.threadID)["cwd"]), GoalMoveGit.realPath(there.workspace))
            XCTAssertEqual(original.split(separator: 10).dropFirst(), data.split(separator: 10).dropFirst())
            XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            let back = try mover.moveToLocal(goal.id, host: host, interrupt: false, fullRepositories: [])
            await eventually("Pi native history back on Mac") { w.mac.c.goalMove(back)?.stage == .active && mover.progress[back] == nil }
            let home = try XCTUnwrap(w.mac.c.state.sessions.first { $0.id == lead.id })
            XCTAssertEqual(home.threadID, lead.threadID)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(home.piSessionFile))), original)
        }
    }
    func testPiNativePlacementFailureKeepsVisibleCheckpointAndStartsFresh() async throws {
        let w = try world(), (goal, lead, _) = try preparePi(w, system: true)
        let blocked = w.server.home.appendingPathComponent("pi/sessions")
        try FileManager.default.createDirectory(at: blocked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a folder".utf8).write(to: blocked)
        let host = await connect(w); defer { host.stop() }
        let mover = mover(w, host)
        let out = try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: [])
        await eventually("fallback activated") { w.mac.c.goalMove(out)?.peerActivated == true }
        let there = try XCTUnwrap(w.server.c.state.sessions.first { $0.id == lead.id })
        XCTAssertNotEqual(there.threadID, lead.threadID); XCTAssertNil(there.piSessionFile)
        XCTAssertEqual(there.previousThreadIDs?.last, lead.threadID)
        XCTAssertTrue(there.handoffContext?.contains("ymux_read_handoff") == true)
        let checkpoint = jsonText(try w.server.c.readHandoff(there, args: [:]))
        XCTAssertTrue(checkpoint.contains("pi-move-344")); XCTAssertFalse(checkpoint.contains("private reasoning"))
    }
    func testAgyMoveUsesVisibleACPHistoryAndFreshBindingsEvenForArchivedWorkers() async throws {
        let w = try world()
        let (goal, lead, worker, _) = try goal(on: w.mac, provider: .agy)
        let source = w.mac.c, target = w.server.c
        let cli = w.root.appendingPathComponent("agy")
        let thread = UUID().uuidString, archived = UUID().uuidString
        let script = """
        #!/bin/sh
        if [ "$1" = --version ]; then echo 1.6.4; exit; fi
        if [ "$1" = models ]; then printf 'gpt-low\\tFixture\\n'; exit; fi
        test "$1" = acp || exit 1
        read -r init
        echo '{"id":1,"result":{}}'
        read -r load
        case "$load" in *\(thread)*) id=\(thread) ;; *\(archived)*) id=\(archived) ;; *) exit 2 ;; esac
        echo '{"method":"session/update","params":{"sessionId":"'$id'","update":{"sessionUpdate":"user_message_chunk","content":{"text":"request"}}}}'
        echo '{"method":"session/update","params":{"sessionId":"'$id'","update":{"sessionUpdate":"agent_thought_chunk","content":{"text":"hidden"}}}}'
        echo '{"method":"session/update","params":{"sessionId":"'$id'","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"visible"}}}}'
        echo '{"id":2,"result":{}}'
        """
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        source.state.settings.agyExecutable = cli.path
        for i in source.state.sessions.indices where source.state.sessions[i].provider == .agy {
            source.state.sessions[i].threadID = source.state.sessions[i].id == worker.id ? archived : thread
            source.state.sessions[i].archived = source.state.sessions[i].id == worker.id
        }
        try source.persist()
        target.state.settings.agyExecutable = w.root.appendingPathComponent("missing-agy").path
        let host = await connect(w); defer { host.stop() }
        let mover = mover(w, host)
        let (blocked, _) = try await mover.preflight(localGoal: goal.id, to: host)
        XCTAssertTrue(blocked.blockers.contains(AgyCatalog.moveUnavailable))
        target.state.settings.agyExecutable = cli.path
        let (ready, _) = try await mover.preflight(localGoal: goal.id, to: host)
        XCTAssertEqual(ready.blockers, [])
        let move = try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: [])
        await eventually("Antigravity checkpoint imported") { source.goalMove(move)?.peerActivated == true || mover.progress[move]?.error != nil }
        XCTAssertNil(mover.progress[move]?.error)
        for original in [lead, worker] {
            let thread = original.id == worker.id ? archived : thread
            let moved = try XCTUnwrap(target.state.sessions.first { $0.id == original.id })
            XCTAssertEqual(moved.archived, original.id == worker.id)
            XCTAssertEqual(moved.threadID, "agy-new-" + moved.id)
            XCTAssertEqual(moved.previousThreadIDs?.last, thread)
            XCTAssertTrue(moved.handoffContext?.contains("ymux_read_handoff") == true)
            let checkpoint = try target.readHandoff(moved, args: [:])
            let text = try XCTUnwrap(checkpoint["text"] as? String)
            XCTAssertTrue(text.contains("visible")); XCTAssertFalse(text.contains("hidden"))
            XCTAssertEqual(source.state.sessions.first { $0.id == original.id }?.threadID, thread)
        }
    }

    func testAgyOwnerChoiceRefusesOlderHostBeforeFreezing() async throws {
        let w = try world(), (goal, _, _, _) = try goal(on: w.mac)
        let i = try XCTUnwrap(w.mac.c.state.goals?.firstIndex(where: { $0.id == goal.id }))
        w.mac.c.state.goals![i].ownerReplacementModelChoice = ModelChoice(provider: .agy, model: "helium", effort: "low")
        w.service.withheldFeatures.insert(HostAPI.Feature.agyHarness.rawValue)
        let host = await connect(w); defer { host.stop() }
        let mover = mover(w, host)
        do { _ = try await mover.preflight(localGoal: goal.id, to: host); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("Antigravity")) }
        XCTAssertThrowsError(try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: []))
        XCTAssertNil(w.mac.c.state.goals?[i].move)
    }

    func testPiHistoryRefusesAnOlderHostBeforeFreezing() async throws {
        let w = try world(), (goal, _, _) = try preparePi(w, system: false)
        w.service.withheldFeatures.insert(HostAPI.Feature.piHarness.rawValue)
        let host = await connect(w); defer { host.stop() }
        let mover = mover(w, host)
        do { _ = try await mover.preflight(localGoal: goal.id, to: host); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("Pi")) }
        XCTAssertThrowsError(try mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: []))
        XCTAssertNil(w.mac.c.state.goals?.first { $0.id == goal.id }?.move)
    }
}
