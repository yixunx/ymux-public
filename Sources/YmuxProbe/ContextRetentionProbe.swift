import Foundation
import YmuxCore

/// Long-session context-retention benchmark (docs/context-retention.md). Each trial builds a goal history
/// through ymux's real channels on a private Codex host, applies one context condition, then quizzes the
/// lead and a worker and scores their answers deterministically. It measures; it does not pass or fail.
///
///   swift run ymux-probe --context-retention [--conditions baseline,compact,restart,handoff]
///       [--trials 1] [--churn 0] [--compact-every 0] [--filler-kb 0] [--model <name>] [--out <dir>]
///
/// `--churn N` adds N rounds of ordinary ymux traffic after the facts are planted, so the conversations fill
/// with goal reviews, inbox deliveries, ymux tool calls and the per-turn policy before the condition applies.
/// `--compact-every K` also compacts the lead and worker A after every K churn rounds, as repeated automatic
/// compaction would in a long session, so later summaries are built on earlier ones.
extension Probe {
    @MainActor static func contextRetentionProbe() async throws {
        func option(_ name: String) -> String? {
            guard let i = CommandLine.arguments.firstIndex(of: name), CommandLine.arguments.indices.contains(i + 1) else { return nil }
            return CommandLine.arguments[i + 1]
        }
        let conditions = (option("--conditions") ?? "baseline,compact,restart,handoff").split(separator: ",").map(String.init)
        guard conditions.allSatisfy({ ["baseline", "compact", "restart", "handoff"].contains($0) }) else { throw YmuxError.message("Conditions are baseline, compact, restart and handoff") }
        let trials = max(1, Int(option("--trials") ?? "1") ?? 1), churn = max(0, Int(option("--churn") ?? "0") ?? 0), compactEvery = max(0, Int(option("--compact-every") ?? "0") ?? 0), fillerKB = max(0, Int(option("--filler-kb") ?? "0") ?? 0)
        let out = URL(fileURLWithPath: option("--out") ?? FileManager.default.temporaryDirectory.appendingPathComponent("ymux-context-retention-" + UUID().uuidString).path)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        print("CONTEXT RETENTION v\(ContextRetention.version) → \(out.path)")
        var results: [Object] = []
        for trial in 1...trials {
            for condition in conditions {
                do {
                    let result = try await contextRetentionTrial(condition: condition, trial: trial, churn: churn, compactEvery: compactEvery, fillerKB: fillerKB, model: option("--model"), out: out)
                    results.append(result)
                    print("RESULT \(condition) #\(trial): lead \(result["lead_summary"]!)  worker \(result["worker_summary"]!)")
                } catch {
                    // A stalled provider turn invalidates one trial, not the run; it is reported, never scored.
                    results.append(["condition": condition, "trial": trial, "error": error.localizedDescription])
                    print("TRIAL FAILED \(condition) #\(trial): \(error.localizedDescription)")
                }
            }
        }
        let summary: Object = ["version": ContextRetention.version, "churn": churn, "compact_every": compactEvery, "filler_kb": fillerKB, "trials": results]
        try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]).write(to: out.appendingPathComponent("summary.json"))
        print("CONTEXT RETENTION COMPLETE \(out.appendingPathComponent("summary.json").path)")
    }

    @MainActor static func contextRetentionTrial(condition: String, trial: Int, churn: Int, compactEvery: Int, fillerKB: Int, model: String?, out: URL) async throws -> Object {
        let started = Date()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-context-\(condition)-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        let alpha = projects.appendingPathComponent("alpha"), beta = projects.appendingPathComponent("beta")
        for project in [alpha, beta] { try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("TRIAL \(condition) #\(trial) DATA \(root.path)")
        await c.refreshModelCatalog()
        let choice = try cheapCodexChoice(c.availableModelChoices, preferred: model)
        print("MODEL \(choice.label)")

        var usage: [String: Object] = [:], compacted: Set<String> = [], lastTurnItems: [String: [String]] = [:], compactionTurns: [[String]] = []
        let notification = c.client.onNotification
        c.client.onNotification = { method, params in
            notification?(method, params)
            if method == "thread/tokenUsage/updated" { usage[string(params["threadId"])] = object(params["tokenUsage"]) }
            if method == "turn/completed" { lastTurnItems[string(params["threadId"])] = (object(params["turn"])["items"] as? [Object] ?? []).map { string($0["type"]) } }
            if method == "thread/compacted" || (method == "item/completed" && string(object(params["item"])["type"]) == "contextCompaction") { compacted.insert(string(params["threadId"])) }
        }
        var calls: [Object] = []
        let request = c.client.onRequest
        c.client.onRequest = { id, method, params in
            if method == "item/tool/call" { calls.append(["thread": string(params["threadId"]), "tool": string(params["tool"])]) }
            await request?(id, method, params)
        }
        func session(_ id: String) -> Session? { c.state.sessions.first { $0.id == id } }
        // The evaluator authorizes nothing: approvals are declined and recorded, other requests stop the trial.
        var declined: [Object] = [], answering: Set<String> = []
        func declineAttention() throws {
            for request in c.attention where !answering.contains(request.id) {
                guard request.method.contains("Approval") else { throw YmuxError.message("Unexpected \(request.method) from \(session(request.sessionID)?.title ?? request.sessionID)") }
                answering.insert(request.id); declined.append(["session": request.sessionID, "method": request.method])
                Task { try? await c.answer(request, response: ["decision": "decline"]) }
            }
        }
        func goal() -> Goal { c.state.goals!.first { $0.title == ContextRetention.goalTitle }! }
        /// Waits for a turn on `id` that starts after `receipts` and completes, then for every session to go quiet.
        func turn(_ id: () -> String, after receipts: Int, _ label: String, settle: Bool = true) async throws {
            var failure: Error?
            // Provider failures leave deliveries uncertain, and ymux deliberately never replays those: end the trial.
            func failed() -> Bool {
                do { try declineAttention() } catch { failure = error; return true }
                if let s = c.state.sessions.first(where: { $0.activeTurn == nil && $0.lastOutcome.hasPrefix("failed") }) { failure = YmuxError.message("\(s.title) turn \(s.lastOutcome)"); return true }
                if goal().reviewState == "unknown" { failure = YmuxError.message("Goal delivery became uncertain"); return true }
                return false
            }
            try await awaitCondition(label + " started", timeout: 120) { failed() || c.state.receipts.dropFirst(receipts).contains { $0.sessionID == id() } }
            if let failure { throw failure }
            try await awaitCondition(label + " finished", timeout: 300) { failed() || (session(id())?.activeTurn == nil && session(id())?.lastOutcome.isEmpty == false) }
            if let failure { throw failure }
            if settle { try await quiet() }
        }
        func quiet(_ seconds: Int = 8) async throws {
            var calm = 0
            try await awaitCondition("sessions quiet", timeout: 300) {
                calm = c.state.sessions.allSatisfy { $0.activeTurn == nil } ? calm + 1 : 0
                return calm >= seconds * 5
            }
        }

        c.startMaintenance()
        _ = try c.createGoal(title: ContextRetention.goalTitle, detail: ContextRetention.goalDetail, projectIDs: [alpha.path], workState: .human, humanAction: "Answer the fixture", modelChoice: choice)
        var mark = c.state.receipts.count
        try c.postGoalLedgerReply(goal().id, text: ContextRetention.discussionPosts[0])
        try await turn({ goal().managerID }, after: mark, "lead provisioned and acknowledged decision")
        let firstLead = goal().managerID

        var workers: [String] = []
        for (index, report) in ContextRetention.workerReports.enumerated() {
            let worker = try await c.createSession(projectID: alpha.path, title: report.0, workspace: alpha.path, manager: false, readOnly: true, parentID: firstLead, select: false, modelChoice: choice)
            try c.assignGoal(worker, goalID: goal().id, managerID: firstLead, expectedRevision: session(worker)!.revision)
            try await c.send(worker, text: ContextRetention.workerInstruction(report.1, seed: index == 0), caller: "manager:" + firstLead, expectedRevision: session(worker)!.revision)
            workers.append(worker)
        }
        try await awaitCondition("workers report", timeout: 300) { workers.allSatisfy { session($0)?.activeTurn == nil && session($0)?.lastOutcome == "completed" } }
        try await quiet()
        mark = c.state.receipts.count
        try c.postGoalLedgerReply(goal().id, text: ContextRetention.discussionPosts[1])
        try await turn({ firstLead }, after: mark, "lead read worker reports")
        for note in ContextRetention.conversationNotes {
            mark = c.state.receipts.count
            try await c.send(firstLead, text: note)
            try await turn({ firstLead }, after: mark, "lead noted conversation fact")
        }
        mark = c.state.receipts.count
        try await c.send(workers[0], text: ContextRetention.workerFollowUp, caller: "manager:" + firstLead, expectedRevision: session(workers[0])!.revision)
        try await turn({ workers[0] }, after: mark, "worker noted checksum")
        mark = c.state.receipts.count
        try c.postGoalLedgerReply(goal().id, text: ContextRetention.discussionPosts[2])
        try await turn({ firstLead }, after: mark, "lead acknowledged correction")
        if fillerKB > 0 {
            for id in [firstLead, workers[0]] {
                mark = c.state.receipts.count
                try await c.send(id, text: ContextRetention.filler(kilobytes: fillerKB))
                try await turn({ id }, after: mark, "filler")
            }
        }
        var forcedCompactions = 0, compactionEffects: [Object] = []
        // Worker first, so any report its compaction produced is settled before the lead compacts.
        func compact() async throws {
            for id in [workers[0], firstLead] {
                let thread = session(id)!.threadID, output = session(id)!.latestOutput
                let receipts = c.state.receipts.count, updates = (c.state.supervisorUpdates ?? []).map(\.id)
                compacted.remove(thread); lastTurnItems[thread] = nil
                _ = try await c.client.call("thread/compact/start", ["threadId": thread])
                try await awaitCondition("compaction of \(id)", timeout: 300) { compacted.contains(thread) && session(id)?.activeTurn == nil && lastTurnItems[thread] != nil }
                compactionTurns.append(lastTurnItems[thread] ?? [])
                forcedCompactions += 1
                try await quiet()
                compactionEffects.append(["session": id == firstLead ? "lead" : "worker", "output_kept": session(id)?.latestOutput == output,
                                          "turns_started": c.state.receipts.dropFirst(receipts).count,
                                          "new_inbox_updates": (c.state.supervisorUpdates ?? []).filter { !updates.contains($0.id) }.map(\.kind)])
            }
        }
        var rounds: [Object] = []
        for round in stride(from: 1, through: churn, by: 1) {
            let receipts = c.state.receipts.count, tools = calls.count
            let worker = workers[(round - 1) % workers.count]
            mark = c.state.receipts.count
            try await c.send(worker, text: ContextRetention.churnInstruction(round), caller: "manager:" + firstLead, expectedRevision: session(worker)!.revision)
            try await turn({ worker }, after: mark, "churn \(round) worker")
            mark = c.state.receipts.count
            try c.postGoalLedgerReply(goal().id, text: ContextRetention.churnPost(round))
            try await turn({ firstLead }, after: mark, "churn \(round) lead")
            let leadThread = session(firstLead)!.threadID
            rounds.append(["round": round, "lead_turns": c.state.receipts.dropFirst(receipts).filter { $0.sessionID == firstLead }.count,
                           "lead_tools": calls.dropFirst(tools).filter { string($0["thread"]) == leadThread }.map { string($0["tool"]) },
                           "lead_input_tokens": object(usage[leadThread]?["last"])["inputTokens"] ?? NSNull(),
                           "worker_a_input_tokens": object(usage[session(workers[0])!.threadID]?["last"])["inputTokens"] ?? NSNull()])
            if compactEvery > 0, round % compactEvery == 0, round < churn || condition != "compact" { try await compact() }
            print("CHURN \(round)/\(churn) lead tokens \(rounds.last!["lead_input_tokens"]!) turns \(rounds.last!["lead_turns"]!)")
        }
        func composition(_ id: String) async -> Object {
            guard let thread = session(id)?.threadID, let read = try? await c.client.call("thread/read", ["threadId": thread]),
                  let text = try? String(contentsOfFile: string(object(read["thread"])["path"]), encoding: .utf8) else { return [:] }
            return ContextRetention.composition(rollout: text)
        }
        let historyComposition: Object = ["lead": await composition(firstLead), "worker": await composition(workers[0])]
        let naturalCompactions = max(0, compacted.count - forcedCompactions)
        let historyUsage: Object = ["lead": usage[session(firstLead)!.threadID] ?? [:], "worker": usage[session(workers[0])!.threadID] ?? [:]]

        switch condition {
        case "compact":
            try await compact()
        case "restart":
            try await c.restartHost()
            try await quiet()
        case "handoff":
            // A project change replaces the goal's owner with a new conversation: the real handoff path.
            try c.setGoalProjects(goal().id, projectIDs: [beta.path], expectedRevision: goal().revision)
            try await awaitCondition("replacement lead", timeout: 180) { goal().managerID != firstLead && session(goal().managerID)?.threadID.isEmpty == false }
            try await quiet()
        default: break
        }
        let lead = goal().managerID

        func ask(_ id: String, _ facts: [ContextRetention.Fact]) async throws -> Object {
            let before = calls.count, mark = c.state.receipts.count, askedAt = Date()
            try await c.send(id, text: ContextRetention.quiz(facts))
            // Read the answer before settling: a later inbox or review turn would replace latestOutput.
            try await turn({ id }, after: mark, "quiz", settle: false)
            let thread = session(id)!.threadID
            let reply = session(id)!.latestOutput
            try await quiet()
            let score = ContextRetention.score(reply, facts: facts)
            let tools = calls.dropFirst(before).filter { string($0["thread"]) == thread }.map { string($0["tool"]) }
            let tokens = object(usage[thread]?["last"]), window = usage[thread]?["modelContextWindow"]
            return ["reply": reply, "score": try JSONSerialization.jsonObject(with: JSONEncoder().encode(score)), "fraction": score.fraction,
                    "tools": tools, "seconds": Date().timeIntervalSince(askedAt), "input_tokens": tokens["inputTokens"] ?? NSNull(), "context_window": window ?? NSNull()]
        }
        let quizComposition: Object = ["lead": await composition(lead), "worker": await composition(workers[0])]
        let leadResult = try await ask(lead, ContextRetention.leadFacts)
        let workerResult = try await ask(workers[0], ContextRetention.workerFacts)
        func summary(_ result: Object) -> String {
            let score = object(result["score"]), channels = object(score["byChannel"]).sorted { $0.key < $1.key }
            return channels.map { "\($0.key) \(($0.value as? [Int])?[0] ?? 0)/\(($0.value as? [Int])?[1] ?? 0)" }.joined(separator: ", ") +
                ((score["stale"] as? [String]).map { $0.isEmpty ? "" : " stale \($0)" } ?? "") + " tools \((result["tools"] as? [String])?.count ?? 0)"
        }
        let result: Object = ["condition": condition, "trial": trial, "model": choice.id, "filler_kb": fillerKB, "data": root.path,
                              "lead_replaced": lead != firstLead, "churn": churn, "compact_every": compactEvery, "forced_compactions": forcedCompactions, "compaction_turn_items": compactionTurns, "compaction_effects": compactionEffects, "lead_inbox_after": (c.state.supervisorUpdates ?? []).filter { $0.managerID == lead }.map(\.kind), "churn_rounds": rounds, "natural_compactions": naturalCompactions, "history_composition": historyComposition, "quiz_composition": quizComposition, "declined_approvals": declined, "history_usage": historyUsage, "lead": leadResult, "worker": workerResult,
                              "lead_summary": summary(leadResult), "worker_summary": summary(workerResult), "seconds": Date().timeIntervalSince(started)]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: out.appendingPathComponent("\(condition)-\(trial).json"))
        try c.persist("probe.context_retention")
        return result
    }

    /// The evaluator should be cheap: honour an explicit model, otherwise prefer a small Codex model at low effort.
    static func cheapCodexChoice(_ choices: [ModelChoice], preferred: String?) throws -> ModelChoice {
        let codex = choices.filter { $0.provider == .codex }
        if let preferred {
            guard let match = codex.first(where: { $0.model == preferred && $0.effort == "low" }) ?? codex.first(where: { $0.model == preferred }) else { throw YmuxError.message("Model \(preferred) is not in the Codex catalog") }
            return match
        }
        let low = codex.filter { $0.effort == "low" }
        guard let choice = low.first(where: { ["luna", "mini", "nano", "spark"].contains(where: $0.model.contains) }) ?? low.first ?? codex.first else { throw YmuxError.message("No Codex models are available") }
        return choice
    }
}
