import Foundation
import YmuxCore

@main struct Probe {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        do {
            if CommandLine.arguments.contains("--context-retention") { try await contextRetentionProbe(); return }
            if CommandLine.arguments.contains("--provider-checkpoint") { try await providerModelsProbe(); return }
            if CommandLine.arguments.contains("--provider-reverse") { try await providerModelsProbe(); return }
            if CommandLine.arguments.contains("--provider-lifecycle") { try await providerModelsProbe(); return }
            if CommandLine.arguments.contains("--provider-models") { try await providerModelsProbe(); return }
            if CommandLine.arguments.contains("--model-refresh-fixture") { try modelRefreshFixture(); return }
            if CommandLine.arguments.contains("--agent-update-fixture") { try agentUpdateFixture(); return }
            if CommandLine.arguments.contains("--goal-pin-fixture") { try await goalPinFixture(); return }
            if CommandLine.arguments.contains("--goal-reorder-fixture") { try goalReorderFixture(); return }
            if CommandLine.arguments.contains("--goal-manager-reorder") { try await goalManagerReorderProbe(); return }
            if CommandLine.arguments.contains("--preview-fixture") { try previewFixture(); return }
            if CommandLine.arguments.contains("--preview-snapshot") { try previewSnapshot(); return }
            if CommandLine.arguments.contains("--storage-check") { try storageCheck(); return }
            if CommandLine.arguments.contains("--live-check-setup") { try liveCheckSetup(); return }
            if CommandLine.arguments.contains("--perf-fixture") { try perfFixture(); return }
            if CommandLine.arguments.contains("--stall-bench") { try await stallBench(); return }
            #if YMUX_PHONE  // Phone/, which a build without phone access leaves out (#310)
            if CommandLine.arguments.contains("--phone-fixture") { try await phoneFixture(); return }
            #else
            if CommandLine.arguments.contains("--phone-fixture") { fputs("This ymux-probe was built with YMUX_NO_PHONE=1, without phone access.\n", stderr); exit(64) }
            #endif
            if CommandLine.arguments.contains("--headless-pi") { try await headlessPiProbe(); return }
            if CommandLine.arguments.contains("--headless-claude") { try await headlessClaudeProbe(); return }
            if CommandLine.arguments.contains("--manager-inbox-fixture") { try await managerInboxProbe(live: false); return }
            if CommandLine.arguments.contains("--past-sessions-fixture") { try pastSessionsFixture(); return }
            if CommandLine.arguments.contains("--past-sessions") { try await pastSessionsProbe(); return }
            if CommandLine.arguments.contains("--manager-inbox-live") { try await managerInboxProbe(live: true); return }
            if CommandLine.arguments.contains("--manager-discussion") { try await managerDiscussionProbe(); return }
            if CommandLine.arguments.contains("--headless-codex") { try await headlessCodexProbe(); return }
            if CommandLine.arguments.contains("--headless-requests") { try await headlessRequestsProbe(); return }
            if CommandLine.arguments.contains("--panel-host") { try await panelHost(); return }
            if CommandLine.arguments.contains("--remote-panel") { try await remotePanelProbe(); return }
            if CommandLine.arguments.contains("--session-feed") { try await sessionFeedProbe(); return }
            if CommandLine.arguments.contains("--session-feed-fixture") { try await sessionFeedFixture(); return }
            if CommandLine.arguments.contains("--native-approvals") { try await nativeApprovalsProbe(); return }
            if CommandLine.arguments.contains("--remote-host") { try await remoteHostProbe(); return }
            if CommandLine.arguments.contains("--goal-move-fixture") { try goalMoveFixture(); return }
            if CommandLine.arguments.contains("--review-sidebar-fixture") { try await reviewSidebarFixture(); return }
            if CommandLine.arguments.contains("--goal-links-fixture") { try await goalLinksFixture(); return }
            if CommandLine.arguments.contains("--inline-apps-fixture") { try await inlineAppsFixture(); return }
            if CommandLine.arguments.contains("--goal-move") { try await goalMoveProbe(); return }
            if CommandLine.arguments.contains("--local-task-fixture") { try localTaskFixture(); return }
            if CommandLine.arguments.contains("--local-task-request") { try localTaskRequest(); return }
            if CommandLine.arguments.contains("--local-task-paths") { try await localTaskPathsProbe(); return }
            if CommandLine.arguments.contains("--local-task") { try await localTaskProbe(); return }
            if CommandLine.arguments.contains("--view-cost") { try await viewCostProbe(); return }
            if CommandLine.arguments.contains("--comment-edit-fixture") { try commentEditFixture(); return }
            if CommandLine.arguments.contains("--goal-restart-recovery") { try await goalRestartRecoveryProbe(); return }
            if CommandLine.arguments.contains("--goal-reconciliation") { try await goalReconciliationProbe(); return }
            if CommandLine.arguments.contains("--goal-project-routing") { try await goalProjectRoutingProbe(); return }
            if CommandLine.arguments.contains("--sidebar-discussion-fixture") { try sidebarDiscussionFixture(); return }
            if CommandLine.arguments.contains("--project-icons-fixture") { try projectIconsFixture(); return }
            if CommandLine.arguments.contains("--project-archive-fixture") { try projectArchiveFixture(); return }
            if CommandLine.arguments.contains("--project-instructions") { try await projectInstructionsProbe(); return }
            if CommandLine.arguments.contains("--ledger-links-fixture") { try ledgerLinksFixture(); return }
            if CommandLine.arguments.contains("--owner-replies") { try await ownerRepliesProbe(); return }
            if CommandLine.arguments.contains("--pending-work-reply") { try await pendingWorkReplyProbe(); return }
            if CommandLine.arguments.contains("--artifact-edits") { try await artifactEditsProbe(); return }
            if CommandLine.arguments.contains("--goal-ownership") { try await goalOwnershipProbe(); return }
            if CommandLine.arguments.contains("--cross-goal") { try await crossGoalProbe(); return }
            if CommandLine.arguments.contains("--cross-goal-live") { try await crossGoalLiveProbe(); return }
            if CommandLine.arguments.contains("--goal-direct-turns") { try await goalDirectTurnProbe(); return }
            if CommandLine.arguments.contains("--standalone") { try await standaloneProbe(); return }
            if CommandLine.arguments.contains("--navigation") { try await navigationProbe(); return }
            if CommandLine.arguments.contains("--goal-ledger") { try await goalLedgerProbe(); return }
            if CommandLine.arguments.contains("--goal-hierarchy") { try await goalHierarchyProbe(); return }
            if CommandLine.arguments.contains("--goal-coordination") { try await goalCoordinationProbe(); return }
            if CommandLine.arguments.contains("--manager-cadence") { try await managerCadenceProbe(); return }
            if CommandLine.arguments.contains("--worker-title") { try await workerTitleProbe(); return }
            if CommandLine.arguments.contains("--worker-delegation") { try await workerDelegationProbe(); return }
            if CommandLine.arguments.contains("--goal-completion") { try await goalCompletionProbe(); return }
            if CommandLine.arguments.contains("--goal-projects") { try await goalProjectProbe(); return }
            if CommandLine.arguments.contains("--external-wait") { try await externalWaitProbe(); return }
            if CommandLine.arguments.contains("--goal-artifacts") { try await goalArtifactProbe(); return }
            if CommandLine.arguments.contains("--action-reply") { try await humanActionReplyProbe(); return }
            if CommandLine.arguments.contains("--goal-ui") { try await goalUIProbe(); return }
            if CommandLine.arguments.contains("--clear-roles") { try await clearRolesProbe(); return }
            if CommandLine.arguments.contains("--clear") { try await clearProbe(); return }
            if CommandLine.arguments.contains("--restore-timing") { try await restoreTimingProbe(); return }
            if CommandLine.arguments.contains("--drain") { try await drainProbe(); return }
            if CommandLine.arguments.contains("--goals") { try await goalProbe(); return }
            if CommandLine.arguments.contains("--supervision") { try await supervisionProbe(); return }
            if CommandLine.arguments.contains("--blank-recovery") { try await blankRecoveryProbe(); return }
            if CommandLine.arguments.contains("--attention") { try await attentionProbe(); return }
            if CommandLine.arguments.contains("--onboarding") { try await onboardingProbe(); return }
            if CommandLine.arguments.contains("--delegation") { try await delegationProbe(); return }
            if CommandLine.arguments.contains("--workspace") { try await workspaceProbe(); return }
            let path = CommandLine.arguments.dropFirst().first ?? "/tmp/ymux-probe-\(UUID().uuidString)"
            let host = try CodexHost(directory: URL(fileURLWithPath: path)); let client = RPCClient()
            client.onNotification = { method, params in
                if ["turn/started", "turn/completed", "serverRequest/resolved"].contains(method) { print("EVENT \(method) \(jsonText(params))") }
            }
            client.onRequest = { id, method, params in
                print("REQUEST \(method) call=\(string(params["callId"]))")
                if method == "item/tool/call" { try? await client.respond(id, result: ["contentItems": [["type": "inputText", "text": "probe-pong"]], "success": true]) }
                else { await client.reject(id, message: "Probe does not approve actions") }
            }
            try await host.connect(client, executable: CodexHost.defaultExecutable())
            defer { client.disconnect(); try? host.stopOwned() }
            print("CONNECTED \(host.record!.version)")
            let result = try await client.call("thread/start", ["cwd": path, "sandbox": "read-only", "approvalPolicy": "never", "dynamicTools": [["name": "ymux_probe_ping", "description": "Return probe-pong for integration verification", "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false]]]])
            let threadID = string(object(result["thread"])["id"]); print("THREAD \(threadID)")
            try Data(threadID.utf8).write(to: URL(fileURLWithPath: path).appendingPathComponent("thread-id"))
            _ = try await client.call("turn/start", ["threadId": threadID, "input": [["type": "text", "text": "Call ymux_probe_ping exactly once, then reply with only the returned text. Do not call other tools."]]])
            print("READY FOR TERMINAL ATTACH \(host.record!.endpoint)")
            for _ in 0..<600 { try await Task.sleep(nanoseconds: 1_000_000_000) }
        } catch { fputs("PROBE ERROR: \(error.localizedDescription)\n", stderr); exit(1) }
    }
    @MainActor static func seedBlankManager(root: URL) async throws -> Session {
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        try await c.connect()
        defer { c.client.disconnect(); try? c.host.stopOwned() }
        let project = c.projects[0]
        let id = try await c.createSession(projectID: project.id, title: "Blank recovery manager", workspace: project.path, manager: true, readOnly: true)
        try await c.refresh(id)
        c.state.sessions[0].revision = 1; try c.persist() // Legacy control-only revision, before shared interaction.
        let saved = c.state.sessions[0]
        c.client.disconnect(); try c.host.stopOwned()
        for _ in 0..<50 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if (try? c.host.clearStoppedRecord()) != nil { return saved }
        }
        throw YmuxError.message("Scratch host did not stop")
    }
    @MainActor static func blankRecoveryProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-blank-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/meta"), withIntermediateDirectories: true)
        print("WORKSPACE \(root.path)")
        let saved = try await seedBlankManager(root: root)
        // A fresh coordinator reloads SQLite after the original owner is released.
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.discoverProjects()
        guard c.state.sessions[0].id == saved.id, c.state.sessions[0].activity == "Unknown" else { throw YmuxError.message("Did not reload blank manager") }
        try await c.connect()
        defer { c.client.disconnect(); try? c.host.stopOwned() }
        guard c.errorMessage == nil, c.state.sessions[0].id == saved.id, c.state.sessions[0].activity == "Idle", c.state.sessions[0].revision == saved.revision else {
            throw YmuxError.message("Blank manager recovery failed: \(c.errorMessage ?? c.state.sessions[0].activity)")
        }
        print("PASS blank manager reloaded from SQLite and recovered as Idle; binding replaced: \(saved.threadID != c.state.sessions[0].threadID)")
        let toolsBefore = c.state.toolResults.count
        try await c.send(saved.id, text: "Call ymux_list_projects exactly once, then reply exactly YMUX_BLANK_RECOVERED. Do not use other tools.")
        for _ in 0..<150 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let session = c.state.sessions[0]
            if session.activeTurn == nil && session.lastOutcome == "completed" {
                guard session.latestOutput.contains("YMUX_BLANK_RECOVERED"), c.state.toolResults.count > toolsBefore else { throw YmuxError.message("Recovered manager did not call its tool and finish") }
                print("PASS first instruction accepted and manager tool completed")
                let threadID = session.threadID
                try await c.restartHost()
                guard c.errorMessage == nil, c.state.sessions[0].threadID == threadID,
                      c.state.sessions[0].activity == "Idle", c.state.sessions[0].latestOutput.contains("YMUX_BLANK_RECOVERED") else { throw YmuxError.message("Established conversation was not restored") }
                print("PASS established manager preserved thread identity and history after another restart")
                return
            }
        }
        throw YmuxError.message("Recovered manager turn timed out")
    }
    @MainActor static func attentionProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-attention-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/meta"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        try await c.connect(); defer { c.client.disconnect(); try? c.host.stopOwned() }
        let project = c.projects[0]
        let started = try await c.client.call("thread/start", ["cwd": project.path, "sandbox": "read-only", "approvalPolicy": "on-request"])
        let tid = string(object(started["thread"])["id"])
        var session = Session(projectID: project.id, title: "Question probe", workspace: project.path)
        session.threadID = tid; c.state.sessions.append(session)
        let sid = session.id
        let model = string(started["model"])
        guard !model.isEmpty else { throw YmuxError.message("Resume did not report model") }
        _ = try await c.client.call("turn/start", ["threadId": tid, "collaborationMode": ["mode": "plan", "settings": ["model": model]], "input": [["type": "text", "text": "This is a request_user_input integration test. Call request_user_input exactly once to ask which color to use, Blue or Green. Do not use any other tools. After receiving my answer, briefly acknowledge it."]]])
        for _ in 0..<120 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            if let q = c.attention.first(where: { $0.method == "item/tool/requestUserInput" }) {
                print("PASS live question routed to matching session")
                try await c.steer(sid, text: "After the answer arrives, reply exactly YMUX_STEER_OK. Do not call any more tools.")
                print("PASS active-turn steering accepted")
                let questions = q.params["questions"] as? [Object] ?? []
                var answers: Object = [:]
                for question in questions { answers[string(question["id"])] = ["answers": ["Blue"]] }
                try await c.answer(q, response: ["answers": answers])
                for _ in 0..<90 {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    if c.state.sessions[0].activeTurn == nil {
                        guard c.attention.isEmpty, c.state.sessions[0].latestOutput.contains("YMUX_STEER_OK") else { throw YmuxError.message("Reply/steer did not reconcile: \(c.state.sessions[0].latestOutput)") }
                        print("PASS answer correlated, request resolved, steering reflected in result"); return
                    }
                }
                throw YmuxError.message("Question reply timed out")
            }
        }
        throw YmuxError.message("No structured question observed")
    }
    @MainActor static func waitFor(_ marker: String, sessionID: String, coordinator: Coordinator) async throws {
        for _ in 0..<150 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            if let session = coordinator.state.sessions.first(where: { $0.id == sessionID }), session.activeTurn == nil {
                if session.lastOutcome == "completed", session.latestOutput.contains(marker) { return }
                if session.lastOutcome == "failed" { throw YmuxError.message("Probe turn failed before \(marker): \(session.latestOutput)") }
            }
        }
        throw YmuxError.message("Timed out waiting for \(marker)")
    }
    @MainActor static func onboardingProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-onboarding-probe-\(UUID().uuidString)")
        let active = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: active.appendingPathComponent("notes"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = active.path
        await c.discoverProjectsAsync()
        guard let project = c.projects.first else { throw YmuxError.message("Missing project") }
        try await c.connect()
        defer { c.client.disconnect(); try? c.host.stopOwned() }
        for index in 1...13 {
            _ = try await c.createSession(projectID: project.id, title: "Worker \(index)", workspace: project.path, manager: false)
        }
        guard c.state.sessions.count == 13, c.state.sessions.allSatisfy({ !$0.readOnly && !$0.threadID.isEmpty }) else { throw YmuxError.message("Worker creation/default failed") }
        print("PASS 13 writable workers sharing a notes folder; no worker cap")
        let worker = c.state.sessions[0]
        try await c.send(worker.id, text: "Verification only: create a file named ymux-write-check.txt in the current workspace with exactly WRITABLE_DEFAULT_OK. Do not read any other files, change anything else, or access the network. Then reply WRITABLE_DEFAULT_OK.")
        try await waitFor("WRITABLE_DEFAULT_OK", sessionID: worker.id, coordinator: c)
        let contents = try String(contentsOf: URL(fileURLWithPath: project.path).appendingPathComponent("ymux-write-check.txt"), encoding: .utf8)
        guard contents.trimmingCharacters(in: .whitespacesAndNewlines) == "WRITABLE_DEFAULT_OK" else { throw YmuxError.message("Wrong file contents") }
        print("PASS default worker wrote a note in its scratch workspace")
        print("DATA \(root.path)")
    }
    /// Uses an ordinary project task, without telling the manager to spawn a worker.
    @MainActor static func delegationProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-delegation-probe-\(UUID().uuidString)")
        let projects = root.appendingPathComponent("projects")
        let meta = projects.appendingPathComponent("meta")
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; await c.discoverProjectsAsync()
        defer { c.client.disconnect(); try? c.host.stopOwned() }
        try await c.connect()
        let managerID = try await c.createSession(projectID: meta.path, title: "Delegation manager", workspace: meta.path, manager: true)
        let managerThread = c.state.sessions.first { $0.id == managerID }!.threadID
        var managerItemTypes: Set<String> = []
        var managerTools: [String] = []
        let originalNotification = c.client.onNotification
        c.client.onNotification = { method, params in
            originalNotification?(method, params)
            if string(params["threadId"]) == managerThread && method == "item/started" {
                managerItemTypes.insert(string(object(params["item"])["type"]))
            }
        }
        let originalRequest = c.client.onRequest
        c.client.onRequest = { id, method, params in
            if string(params["threadId"]) == managerThread && method == "item/tool/call" { managerTools.append(string(params["tool"])) }
            await originalRequest?(id, method, params)
        }
        print("DATA \(root.path)")
        for phase in ["fresh", "resumed"] {
            if phase == "resumed" {
                try await c.restartHost()
                guard c.state.sessions.first(where: { $0.id == managerID })?.threadID == managerThread else { throw YmuxError.message("Manager identity changed") }
            }
            managerItemTypes.removeAll(); managerTools.removeAll()
            let projectName = "case_" + phase
            try await c.send(managerID, text: "Please create a new project named \(projectName) for investigating a reported issue. For this isolated verification, reproduce a slow operation by running /bin/sleep 20 once, then write report.txt in that new project's notes directory containing exactly DELEGATION_\(phase.uppercased())_OK. No other investigation is needed. Do not read or modify anything outside the new project, access the network, or change configuration.")
            var releasedWhileRunning = false
            var workerID: String?
            for _ in 0..<180 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                guard let manager = c.state.sessions.first(where: { $0.id == managerID }) else { throw YmuxError.message("Missing manager") }
                if let worker = c.state.sessions.first(where: { !$0.manager && $0.projectID == projects.appendingPathComponent(projectName).path }) {
                    workerID = worker.id
                    if manager.lastOutcome == "completed" && manager.activeTurn == nil && worker.activeTurn != nil { releasedWhileRunning = true }
                    if worker.lastOutcome == "completed" && worker.activeTurn == nil && manager.activeTurn == nil { break }
                } else if manager.lastOutcome == "completed" && manager.activeTurn == nil { throw YmuxError.message("Manager finished without delegating") }
                if !c.attention.isEmpty { throw YmuxError.message("Probe needs unexpected approval/input; no approval was granted") }
            }
            guard let workerID, let worker = c.state.sessions.first(where: { $0.id == workerID }), worker.lastOutcome == "completed", worker.activeTurn == nil,
                  releasedWhileRunning, managerTools.contains("ymux_create_project"), managerTools.contains("ymux_start_worker") else {
                throw YmuxError.message("Delegation or manager availability check failed for \(phase)")
            }
            let forbidden: Set<String> = ["commandExecution", "fileChange", "mcpToolCall", "webSearch"]
            guard managerItemTypes.isDisjoint(with: forbidden) else { throw YmuxError.message("Manager performed execution work: \(managerItemTypes.sorted())") }
            let contents = try String(contentsOf: projects.appendingPathComponent(projectName).appendingPathComponent("report.txt"), encoding: .utf8)
            guard contents.trimmingCharacters(in: .whitespacesAndNewlines) == "DELEGATION_\(phase.uppercased())_OK" else { throw YmuxError.message("Worker report mismatch") }
            print("PASS \(phase): project created, worker dispatched without explicit delegation request, manager idle while worker active, worker report verified")
            print("MANAGER ITEMS \(managerItemTypes.sorted()); TOOLS \(managerTools)")
        }
    }
    @MainActor static func workspaceProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-workspace-probe-\(UUID().uuidString)")
        let projects = root.appendingPathComponent("projects")
        for name in ["meta", "alpha", "beta"] { try FileManager.default.createDirectory(at: projects.appendingPathComponent(name), withIntermediateDirectories: true) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects()
        print("WORKSPACE \(root.path)")
        try await c.connect()
        defer { c.client.disconnect(); try? c.host.stopOwned() }
        guard let meta = c.projects.first(where: { $0.name == "meta" }), let beta = c.projects.first(where: { $0.name == "beta" }) else { throw YmuxError.message("Missing scratch projects") }
        let managerID = try await c.createSession(projectID: meta.id, title: "Probe manager", workspace: meta.path, manager: true, readOnly: true)
        try await c.refresh(managerID)
        print("PASS blank thread refresh")
        try await c.send(managerID, text: "Use ymux_list_projects, then start exactly one read-only worker in project beta (project ID \(beta.id)), with workspace equal to that project's notesPath. Title: Probe worker. Instruction: Reply with exactly YMUX_WORKER_OK; do not use tools. Then tell me the worker ID and stop; do not poll or call other tools.")
        for _ in 0..<180 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            if let worker = c.state.sessions.first(where: { !$0.manager }), worker.activeTurn == nil, worker.lastOutcome == "completed", c.state.sessions.first(where: { $0.manager })?.activeTurn == nil {
                guard worker.projectID == beta.id, worker.latestOutput.contains("YMUX_WORKER_OK") else { throw YmuxError.message("Wrong cross-project worker result") }
                print("PASS cross-project manager created worker and observed completion")
                let external = RPCClient()
                try await c.host.connect(external, executable: c.state.settings.executable)
                _ = try await external.call("thread/resume", ["threadId": worker.threadID, "cwd": worker.workspace])
                _ = try await external.call("turn/start", ["threadId": worker.threadID, "input": [["type": "text", "text": "Reply exactly YMUX_HUMAN_OK without tools."]]])
                try await waitFor("YMUX_HUMAN_OK", sessionID: worker.id, coordinator: c)
                external.disconnect()
                guard let afterHuman = c.state.sessions.first(where: { $0.id == worker.id }), afterHuman.revision > worker.revision,
                      afterHuman.intent.contains("YMUX_HUMAN_OK") else { throw YmuxError.message("Direct input did not update manager context") }
                do {
                    try await c.send(worker.id, text: "Must not run", caller: "manager", expectedRevision: worker.revision)
                    throw YmuxError.message("Stale manager instruction was accepted")
                } catch { if error.localizedDescription == "Stale manager instruction was accepted" { throw error } }
                try await c.send(managerID, text: "Inspect worker \(worker.id), then use ymux_send_instruction with its CURRENT revision to ask it to reply exactly YMUX_SHARED_OK without tools. The user just interacted directly; no takeover or handback is needed. Stop after dispatching.")
                try await waitFor("YMUX_SHARED_OK", sessionID: worker.id, coordinator: c)
                for _ in 0..<90 {
                    if c.state.sessions.first(where: { $0.id == managerID })?.activeTurn == nil { break }
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
                print("PASS direct second-client input updates intent; stale dispatch rejected; manager tool follows up without handback")
                let savedID = worker.threadID
                try await c.restartHost()
                guard c.state.sessions.first(where: { $0.id == worker.id })?.threadID == savedID else { throw YmuxError.message("Thread identity changed") }
                try await c.send(worker.id, text: "Reply exactly YMUX_RESUMED_OK without tools.")
                for _ in 0..<90 {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    if let resumed = c.state.sessions.first(where: { $0.id == worker.id }), resumed.activeTurn == nil, resumed.latestOutput.contains("YMUX_RESUMED_OK") { print("PASS owned-host restart and same-thread resume")
                        try await c.send(managerID, text: "Call ymux_list_sessions once, then reply exactly YMUX_MANAGER_RESUMED_OK. Do not call any other tools.")
                        for _ in 0..<90 {
                            try await Task.sleep(nanoseconds: 1_000_000_000)
                            if let manager = c.state.sessions.first(where: { $0.manager }), manager.activeTurn == nil, manager.latestOutput.contains("YMUX_MANAGER_RESUMED_OK") {
                                print("PASS manager dynamic tools after host restart"); print("DATA \(root.path)"); return
                            }
                        }
                        throw YmuxError.message("Manager did not resume with dynamic tools") }
                }
                throw YmuxError.message("Resume did not finish in time")
            }
            if let e = c.errorMessage { print("NOTICE \(e)"); c.errorMessage = nil }
        }
        print(c.state.sessions.map { c.sessionInfo($0) }.map(jsonText).joined(separator: "\n"))
        throw YmuxError.message("Manager/worker probe timed out")
    }
}
