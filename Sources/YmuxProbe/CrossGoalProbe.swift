import Foundation
import YmuxCore

/// Goal leads working beside each other (#440, #441, #442), with ymux's own data in a temporary
/// folder. `--cross-goal` runs the acceptance steps against the fixture Codex (no model, no
/// account): two goals' leads read and message each other, a replaced lead still gets the
/// messages, the goal manager forwards one and messages an idle lead, with maintenance delivering
/// idle mail as in the app. `--cross-goal-live` instead runs two real low-effort Codex leads on a
/// private host (YMUX_PROBE_MODEL picks the model), which find each other's goal, ask and answer by goal ID.
extension Probe {
    final class Asked: @unchecked Sendable {
        private let lock = NSLock(); private var texts: [String] = []
        func add(_ text: String) { lock.withLock { texts.append(text) } }
        var all: [String] { lock.withLock { texts } }
    }
    @MainActor static func crossGoalProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-cross-goal-" + UUID().uuidString)
        let alpha = root.appendingPathComponent("projects/alpha")
        try FileManager.default.createDirectory(at: alpha, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        let model = ModelChoice(provider: .codex, model: "fixture", effort: "low")
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "fixture", "supportedReasoningEfforts": [["reasoningEffort": "low"]]]])
        c.state.settings.allowedModels = [model]
        let asked = Asked()
        try await c.connectFixtureCodex(delay: 0.3) { text in asked.add(text); return "FIXTURE_TURN_DONE" }
        defer { c.stopMaintenance(); c.client.disconnect() }
        print("DATA " + root.path)
        let front = try await c.createSession(projectID: alpha.path, title: "Goal manager", workspace: alpha.path, manager: true)
        c.startMaintenance()
        let a = try c.createGoal(title: "Alpha load tests", detail: "Owns the shared test stack. Load tests run Mon/Wed/Fri 09:00-12:00; Tuesday 14:00-16:00 is free.", projectIDs: [alpha.path], modelChoice: model)
        let b = try c.createGoal(title: "Beta rollout", detail: "Needs the shared stack for one hour without disturbing Alpha's measurements.", projectIDs: [alpha.path], modelChoice: model)
        func goal(_ id: String) -> Goal { c.state.goals!.first { $0.id == id }! }
        func lead(_ id: String) -> Session? { c.goalOwner(goal(id)) }
        func settled() -> Bool { c.state.sessions.allSatisfy { $0.activeTurn == nil } && c.state.goals!.allSatisfy { $0.reviewState != "sending" } }
        try await awaitCondition("both leads started and idle", timeout: 30) { lead(a.id) != nil && lead(b.id) != nil && settled() }
        let frontTurns = { c.state.receipts.filter { $0.sessionID == front && ["turn/start", "turn/steer"].contains($0.operation) }.count }
        let frontBefore = frontTurns()
        var calls = 0
        func call(_ session: Session, _ tool: String, _ args: Object) async -> (ok: Bool, text: String, value: Object) {
            calls += 1
            // The request a Codex app-server makes for a tool call; ymux answers it and keeps the result.
            let id = "cross-goal-\(calls)"
            await c.client.onRequest?(calls, "item/tool/call", ["threadId": session.threadID, "callId": id, "tool": tool, "arguments": args])
            let response = (try? JSONSerialization.jsonObject(with: Data((c.state.toolResults[id] ?? "{}").utf8))) as? Object ?? [:]
            let text = string(((response["contentItems"] as? [Object])?.first)?["text"])
            return (response["success"] as? Bool == true, text, (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object ?? [:])
        }
        func check(_ condition: Bool, _ message: String) throws { guard condition else { throw YmuxError.message("FAIL " + message) }; print("PASS " + message) }
        let leadA = lead(a.id)!, leadB = lead(b.id)!

        // #440
        let list = await call(leadB, "ymux_list_goals", ["query": "alpha"])
        try check(list.ok && (list.value["goals"] as? [Object])?.map({ string($0["id"]) }) == [a.id] && (list.value["goals"] as? [Object])?.first?["other_goal"] as? Bool == true,
                  "#440 B's lead finds goal A with ymux_list_goals query, marked other_goal")
        let read = await call(leadB, "ymux_read_goal", ["goal_id": a.id])
        let ledger = await call(leadB, "ymux_read_goal_ledger", ["goal_id": a.id])
        try check(read.ok && read.value["title"] as? String == "Alpha load tests" && ledger.ok && ledger.text.contains("Tuesday 14:00-16:00 is free"),
                  "#440 B's lead reads goal A's summary and discussion")
        let revisionA = goal(a.id).revision
        let update = await call(leadB, "ymux_update_goal", ["goal_id": a.id, "expected_revision": revisionA, "ledger_message": "Taking the stack"])
        let start = await call(leadB, "ymux_start_worker", ["project_id": alpha.path, "workspace": alpha.path, "title": "x", "instruction": "y", "goal_id": a.id])
        try check(!update.ok && !start.ok && goal(a.id).revision == revisionA, "#440 B's lead can't update goal A or start work in it (\(update.text))")

        // #441
        let ask = await call(leadB, "ymux_message_goal", ["goal_id": a.id, "message": "Which window is free for a one-hour Beta run?"])
        let askID = string(ask.value["message_id"])
        try check(ask.ok && ask.value["recipient_session_id"] as? String == leadA.id, "#441 B's lead messages goal A by goal ID; ymux addresses A's lead")
        try await awaitCondition("A's idle lead gets the message as idle mail", timeout: 20) { asked.all.contains { $0.contains("Message \(askID) from another goal, goal \"Beta rollout\" (goal \(b.id))") } }
        let inboxA = c.inboxResult(leadA.id)["messages"] as? [Object] ?? []
        try check(inboxA.contains { string($0["id"]) == askID && $0["from_goal_id"] as? String == b.id && $0["origin"] as? String == "agent" },
                  "#441 A's lead received it with B's goal ID, as agent evidence (a turn started for it)")
        try check(!asked.all.contains { $0.contains("original manager") && $0.contains(askID) }, "#441 the delivery doesn't call it an instruction from the goal's manager")
        try await awaitCondition("settled", timeout: 20, predicate: settled)
        try c.acknowledgeInbox(leadA.id, ids: [askID])
        let answer = await call(leadA, "ymux_message_goal", ["goal_id": b.id, "message": "Tuesday 14:00-16:00 is free.", "reply_to": askID])
        try check(answer.ok, "#441 A's lead answers goal B by goal ID with reply_to")
        try await awaitCondition("B's idle lead gets the answer", timeout: 20) { asked.all.contains { $0.contains("from another goal, goal \"Alpha load tests\" (goal \(a.id))") && $0.contains("In reply to message \(askID)") } }
        try check(true, "#441 B's lead received the answer with A's goal ID and the reply_to")
        try check(frontTurns() == frontBefore && !(c.state.supervisorUpdates ?? []).contains { $0.managerID == front }, "#441 the goal manager had no turn and no mail for the exchange")
        try await awaitCondition("settled", timeout: 20, predicate: settled)

        // A replaced lead: a message queued for the old one, and one sent after, both reach the new one.
        c.stopMaintenance()
        let pending = await call(leadB, "ymux_message_goal", ["goal_id": a.id, "message": "Queued before A's lead is replaced"])
        try c.replaceGoalOwner(a.id, expectedRevision: goal(a.id).revision)
        try await awaitCondition("A's new lead", timeout: 30) { lead(a.id).map { $0.id != leadA.id } ?? false }
        let newA = lead(a.id)!
        let after = await call(leadB, "ymux_message_goal", ["goal_id": a.id, "message": "Sent after A's lead was replaced"])
        let newInbox = (c.inboxResult(newA.id)["messages"] as? [Object] ?? []).map { string($0["id"]) }
        try check(pending.ok && after.ok && newA.id != leadA.id && after.value["recipient_session_id"] as? String == newA.id
                  && Set(newInbox).isSuperset(of: [string(pending.value["message_id"]), string(after.value["message_id"])]),
                  "#441 after A's lead is replaced, the queued message and a new one reach the new lead")
        c.startMaintenance()
        try await awaitCondition("settled", timeout: 30, predicate: settled)

        // Done, snoozed and paused goals aren't woken.
        try c.setGoalStatus(a.id, status: "snoozed", until: Date().addingTimeInterval(3600))
        let snoozed = await call(leadB, "ymux_message_goal", ["goal_id": a.id, "message": "Ping"])
        try c.setGoalStatus(a.id, status: "active")
        try check(!snoozed.ok && snoozed.text.contains("snoozed"), "#441 a snoozed goal refuses the message rather than waking (\(snoozed.text))")
        try await awaitCondition("settled", timeout: 30, predicate: settled)

        // #442: forward by ID, one limit, idle lead delivery.
        let up = await call(leadB, "ymux_send_message", ["session_id": front, "message": "Please let Alpha know Beta will use Tuesday 14:00-15:00."])
        let frontSession = c.state.sessions.first { $0.id == front }!
        let forward = await call(frontSession, "ymux_forward_message", ["message_id": string(up.value["message_id"]), "goal_id": a.id, "note": "Forwarding Beta's plan."])
        let forwarded = c.state.supervisorUpdates?.first { $0.managerID == newA.id && $0.detail.contains("Original message \(string(up.value["message_id"])) from \(leadB.title)") }
        try check(up.ok && forward.ok && forwarded?.detail.contains("Note from Goal manager:\nForwarding Beta's plan.") == true && forwarded?.detail.contains("Beta will use Tuesday 14:00-15:00.") == true,
                  "#442 the goal manager forwards a message by ID; A's lead gets the original text, its sender and the note")
        let long = await call(frontSession, "ymux_message_goal", ["goal_id": a.id, "message": String(repeating: "r", count: 4600)])
        let tooLong = await call(frontSession, "ymux_send_message", ["session_id": newA.id, "message": String(repeating: "r", count: 8001)])
        try check(long.ok && !tooLong.ok, "#442 a 4,600-character ymux_message_goal is accepted; 8,001 characters are refused by ymux_send_message too")
        try await awaitCondition("settled", timeout: 30, predicate: settled)
        let toIdleLead = await call(frontSession, "ymux_send_message", ["session_id": leadB.id, "message": "Pause the rollout until Tuesday."])
        let inspect = await call(frontSession, "ymux_inspect_session", ["session_id": leadB.id])
        try check(toIdleLead.ok && toIdleLead.value["status"] as? String == "started_turn" && !toIdleLead.text.contains("idle without a goal")
                  && inspect.value["goal_id"] as? String == b.id && inspect.value["goal_role"] as? String == "lead",
                  "#442 the goal manager's message starts an idle lead's turn like a worker's, and inspect shows the lead's goal (\(toIdleLead.text))")
        try await awaitCondition("settled", timeout: 30, predicate: settled)
        try JSONSerialization.data(withJSONObject: ["turn_inputs": asked.all], options: [.prettyPrinted]).write(to: root.appendingPathComponent("turn-inputs.json"))
        print("TURN_INPUTS " + root.appendingPathComponent("turn-inputs.json").path)
        print("CROSS_GOAL_FIXTURE_PASS")
    }

    /// Two real Codex leads on a private host, at the cheapest enabled model and effort.
    @MainActor static func crossGoalLiveProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-cross-goal-live-" + UUID().uuidString)
        let alpha = root.appendingPathComponent("projects/alpha")
        try FileManager.default.createDirectory(at: alpha, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("LIVE_DATA " + root.path)
        await c.refreshModelCatalog()
        let requested = ProcessInfo.processInfo.environment["YMUX_PROBE_MODEL"] ?? ""
        let choices = c.availableModelChoices.filter { $0.provider == .codex }
        print("LIVE_CHOICES " + choices.map { $0.model + "/" + $0.effort }.joined(separator: " "))
        guard let model = choices.first(where: { $0.model == requested && $0.effort == "low" }) ?? choices.first(where: { $0.model.contains("mini") && $0.effort == "low" }) ?? choices.first(where: { $0.effort == "low" }) else {
            throw YmuxError.message("No low-effort Codex model is enabled")
        }
        print("LIVE_MODEL \(model.model) \(model.effort)")
        var calls: [Object] = []
        let original = c.client.onRequest
        c.client.onRequest = { id, method, params in
            if method == "item/tool/call" { calls.append(["thread": string(params["threadId"]), "tool": string(params["tool"]), "arguments": object(params["arguments"])]) }
            await original?(id, method, params)
        }
        let front = try await c.createSession(projectID: alpha.path, title: "Goal manager", workspace: alpha.path, manager: true, readOnly: true)
        c.startMaintenance()
        let a = try c.createGoal(title: "Alpha load tests (probe)", detail: "Isolated ymux verification; do no other work and start no workers. You own a shared test stack whose only free window this week is Tuesday 14:00-16:00. Set work_state=external with an external check (condition: another goal asks about the stack; check_method: wait for an inbox message; next_check_at one day from now) and end your turn. When another goal's lead asks you about the stack, answer it with ymux_message_goal using that goal's goal_id and reply_to its message ID, naming the free window, acknowledge the message, and end your turn.", projectIDs: [alpha.path], modelChoice: model)
        try await awaitCondition("A's lead is waiting", timeout: 300) { c.goalOwner(c.state.goals!.first { $0.id == a.id }!) != nil && c.state.sessions.allSatisfy { $0.activeTurn == nil } && c.state.goals!.first { $0.id == a.id }!.reviewState != "sending" }
        let b = try c.createGoal(title: "Beta rollout (probe)", detail: "Isolated ymux verification; do no other work and start no workers. Another goal on this Mac, titled \"Alpha load tests (probe)\", owns a shared test stack. Find it with ymux_list_goals and read its description with ymux_read_goal_ledger. Then ask its lead, with ymux_message_goal and that goal's goal_id, which window is free for a one-hour run, and end your turn. When the answer arrives in your inbox, post BETA_WINDOW followed by the window as ledger_message, acknowledge the message, set work_state=human with human_actions=[Review the window] and end your turn.", projectIDs: [alpha.path], modelChoice: model)
        // B's description names BETA_WINDOW too: only its lead's post counts.
        func post() -> String? {
            guard let owner = c.goalOwner(c.state.goals!.first { $0.id == b.id }!) else { return nil }
            return c.goalLedger(b.id).last { $0.authorID == owner.id && $0.body.contains("BETA_WINDOW") }?.body
        }
        try await awaitCondition("B's lead posts the window it was told", timeout: 900) { post() != nil && c.state.sessions.allSatisfy { $0.activeTurn == nil } }
        let leadA = c.goalOwner(c.state.goals!.first { $0.id == a.id }!)!, leadB = c.goalOwner(c.state.goals!.first { $0.id == b.id }!)!
        let post = post()!
        let bCalls = calls.filter { string($0["thread"]) == leadB.threadID }, aCalls = calls.filter { string($0["thread"]) == leadA.threadID }
        let frontTurns = c.state.receipts.filter { $0.sessionID == front && ["turn/start", "turn/steer"].contains($0.operation) }.count
        let result: Object = ["model": model.model, "effort": model.effort, "beta_post": post, "beta_calls": bCalls, "alpha_calls": aCalls, "front_turns": frontTurns,
                              "front_mail": (c.state.supervisorUpdates ?? []).filter { $0.managerID == front }.count]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("live.json"))
        print("LIVE_RESULT " + root.appendingPathComponent("live.json").path)
        func used(_ list: [Object], _ tool: String, goal: String) -> Bool { list.contains { string($0["tool"]) == tool && string(object($0["arguments"])["goal_id"]) == goal } }
        guard used(bCalls, "ymux_message_goal", goal: a.id), used(aCalls, "ymux_message_goal", goal: b.id), post.contains("14"), frontTurns == 0 else {
            throw YmuxError.message("FAIL live exchange: B→A \(used(bCalls, "ymux_message_goal", goal: a.id)), A→B \(used(aCalls, "ymux_message_goal", goal: b.id)), post \(post.prefix(200)), goal manager turns \(frontTurns)")
        }
        print("PASS live: B's lead read goal A (\(used(bCalls, "ymux_read_goal_ledger", goal: a.id) ? "ledger" : "no ledger read")), asked by goal ID, A's lead answered by goal ID, B posted the window; the goal manager had no turn")
        print("CROSS_GOAL_LIVE_PASS")
    }
}
