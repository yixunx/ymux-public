import Foundation
import YmuxCore

extension Probe {
    /// `--headless-codex [--restart DIR]`: a Codex lead with no UI (step 4 of the remote
    /// plan). A throwaway workspace and data directory whose private Codex host this probe
    /// starts and stops itself; the goal's lead is Codex's cheapest model.
    ///
    /// The first run creates the goal and waits for the lead to post with ymux_update_goal
    /// and finish its turn, then stops the host. `--restart DIR` opens the same data in a
    /// new process with a new host, sends the goal a message and checks the lead's thread
    /// resumes with its conversation. Approval requests (`attention`) are printed as they
    /// arrive; none is answered.
    @MainActor static func headlessCodexProbe() async throws {
        let args = CommandLine.arguments
        let restart = args.firstIndex(of: "--restart").flatMap { args.indices.contains($0 + 1) ? URL(fileURLWithPath: args[$0 + 1]) : nil }
        let root = restart ?? URL(fileURLWithPath: "/private/tmp/ymux-headless-codex-\(UUID().uuidString.prefix(8))")
        let project = root.appendingPathComponent("projects/Headless codex check")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.discoverProjects()
        c.terminals = PTYTerminalBackend(model: c)
        let start = Date()
        func elapsed() -> String { String(format: "%.1f s", Date().timeIntervalSince(start)) }
        var seenAttention = Set<String>()
        func noteAttention() {
            for a in c.attention where !seenAttention.contains(a.id) {
                seenAttention.insert(a.id)
                print("ATTENTION at \(elapsed()): \(a.method) \(jsonText(a.params).prefix(600))")
            }
        }
        func stopHost() async {
            c.stopMaintenance()
            let pid = c.host.record?.pid
            c.client.disconnect()
            do { try c.host.stopOwned() } catch { print("HOST STOP: \(error.localizedDescription)") }
            let deadline = Date().addingTimeInterval(10)
            while let pid, kill(pid, 0) == 0, Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
            if let pid { print("HOST \(pid) exited=\(kill(pid, 0) != 0) at \(elapsed())") }
            try? c.host.clearStoppedRecord()
        }
        func lead(_ goalID: String) -> Session? {
            (c.state.goals?.first { $0.id == goalID }?.managerID).flatMap { id in c.state.sessions.first { $0.id == id } }
        }
        func wait(_ what: String, seconds: TimeInterval, goalID: String?, _ done: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() {
                noteAttention()
                guard Date() < deadline else {
                    let l = goalID.flatMap(lead)
                    print("TIMEOUT \(what) after \(elapsed()); connection=\(c.connection) lead=\(l.map { "\($0.activity) turn=\($0.activeTurn ?? "-") outcome=\($0.lastOutcome ?? "-")" } ?? "-") error=\(c.errorMessage ?? "-")")
                    await stopHost(); exit(1)
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            print("STEP \(what): \(elapsed())")
        }
        print("WORKSPACE \(root.path)")
        c.startMaintenance()
        try await wait("private Codex host connected", seconds: 90, goalID: nil) { c.client.connected }
        if let r = c.host.record { print("HOST pid \(r.pid) \(r.version) \(r.endpoint); command: " + commandLine(r.pid)) }

        if restart == nil {
            try await wait("Codex models loaded", seconds: 60, goalID: nil) { c.availableModelChoices.contains { $0.provider == .codex } }
            let luna = c.availableModelChoices.filter { $0.provider == .codex && $0.model == "gpt-6-luna" }
            print("LUNA EFFORTS " + luna.map(\.effort).joined(separator: ", "))
            let order = ["minimal", "low", "medium", "high", "xhigh"]
            guard let model = luna.min(by: { (order.firstIndex(of: $0.effort) ?? 9) < (order.firstIndex(of: $1.effort) ?? 9) }) else {
                print("FAIL no gpt-6-luna in \(c.availableModelChoices.filter { $0.provider == .codex }.map(\.id))"); await stopHost(); exit(1)
            }
            print("MODEL \(model.id)")
            let goal = try c.createGoal(title: "Headless codex check", detail: """
                This is a connectivity check of a headless ymux host. Do only this: call ymux_update_goal once on this goal \
                with ledger_message "HEADLESS_CODEX_OK", work_state "human" and human_actions ["Confirm the headless check"]. \
                Don't read files, run commands or start workers.
                """, projectIDs: c.projects.prefix(1).map(\.id), modelChoice: model)
            print("GOAL \(goal.id)")
            try await wait("lead thread started", seconds: 120, goalID: goal.id) { lead(goal.id).map { !$0.threadID.isEmpty } == true }
            try await wait("lead posted HEADLESS_CODEX_OK", seconds: 300, goalID: goal.id) {
                c.goalLedger(goal.id).contains { $0.body.contains("HEADLESS_CODEX_OK") && $0.authorID == lead(goal.id)?.id }
            }
            try await wait("turn completed", seconds: 180, goalID: goal.id) { lead(goal.id).map { $0.activeTurn == nil && $0.activity == "Idle" } == true }
            let l = lead(goal.id)!
            print("POST " + (c.goalLedger(goal.id).last { $0.authorID == l.id }?.body ?? "-"))
            print("LEAD thread \(l.threadID) model \(l.modelChoice?.id ?? "-") sandbox/approval: \(l.readOnly ? "read-only" : "default")")
            try c.persist("probe.headless_codex_first"); c.flushSaves()
            await stopHost()
            print("ATTENTION TOTAL \(seenAttention.count)")
            print("PASS first run; restart with: ymux-probe --headless-codex --restart \(root.path)")
        } else {
            guard let goal = c.state.goals?.first(where: { $0.title == "Headless codex check" }), let before = lead(goal.id) else { print("FAIL no goal"); await stopHost(); exit(1) }
            print("LEAD thread before restart \(before.threadID)")
            try await wait("lead thread restored", seconds: 120, goalID: goal.id) { !c.restoringSessionIDs.contains(before.id) && lead(goal.id)?.activity == "Idle" }
            try c.sendGoalMessage(goal.id, text: "Call ymux_update_goal once on this goal with ledger_message \"HEADLESS_CODEX_RESUMED: \" followed by the exact text you posted earlier in this conversation, keeping work_state human and the same action. Nothing else.")
            try await wait("lead posted HEADLESS_CODEX_RESUMED", seconds: 300, goalID: goal.id) {
                c.goalLedger(goal.id).contains { $0.body.contains("HEADLESS_CODEX_RESUMED") && $0.authorID == before.id }
            }
            print("POST " + (c.goalLedger(goal.id).last { $0.body.contains("HEADLESS_CODEX_RESUMED") }?.body ?? "-"))
            try await wait("turn completed", seconds: 180, goalID: goal.id) { lead(goal.id).map { $0.activeTurn == nil && $0.activity == "Idle" } == true }
            print("LEAD thread after restart \(lead(goal.id)?.threadID ?? "-") same=\(lead(goal.id)?.threadID == before.threadID)")
            try c.persist("probe.headless_codex_restart"); c.flushSaves()
            await stopHost()
            print("ATTENTION TOTAL \(seenAttention.count)")
            print("PASS restart run")
        }
    }
}
