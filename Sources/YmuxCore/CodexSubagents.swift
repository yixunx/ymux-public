import Foundation

/// A turn Codex is running, as `thread/read` and `thread/turns/list` describe it: an agent's
/// own turn, a native subagent's (its own thread and turn, started with `spawn_agent`), or
/// another Codex client's (#462).
public struct CodexTurn: Equatable, Identifiable, Sendable {
    public var threadID: String
    /// Nil when Codex says the thread is running but lists no running turn yet.
    public var turnID: String?
    /// The ymux agent it belongs to, through the subagents that started it; nil for another client's.
    public var sessionID: String?
    /// A subagent's path (`/root/ci_follow`), nickname or kind; nil for a turn that isn't a subagent's.
    public var subagent: String?
    public var workspace: String
    /// When its conversation last changed. Codex updates it with each step of the turn.
    public var lastActivity: Date?
    public var id: String { threadID }
}

/// What an interrupt stopped (#462).
public struct InterruptOutcome: Equatable, Sendable {
    /// Its own turn was running and has been interrupted.
    public var ownTurn = false
    /// The running subagents that were interrupted, and those Codex still runs.
    public var subagents: [String] = []
    public var stillRunning: [String] = []
    /// Whether Codex could say which subagents run. Always false for other providers.
    public var checkedSubagents = false
}

/// Codex keeps a native subagent's turn running when the turn that spawned it is interrupted
/// or ends, and a restart drain waits for it like any other (#462). A ymux agent's subagents
/// are the loaded threads whose chain of `parentThreadId`s reaches its thread. Nothing else is
/// ever interrupted: a thread whose chain can't be read, or ends elsewhere, isn't the agent's.
@MainActor extension Coordinator {
    /// What doesn't change about a Codex thread.
    struct CodexThreadFacts { var parent: String?; var subagent: String?; var workspace: String }
    /// How long an interrupt looks for running subagents and stops them, and the quit's share of its own limit.
    static let subagentStopTimeout: TimeInterval = 5
    static let subagentQuitTimeout: TimeInterval = 2
    /// Two scans in a row must find nothing: a subagent can be starting as its parent stops.
    static let subagentScanInterval: UInt64 = 100_000_000

    // MARK: Reading

    private func readCodexThread(_ id: String, timeout: TimeInterval) async throws -> Object {
        let thread = object(try await client.call("thread/read", ["threadId": id, "includeTurns": false], timeout: timeout)["thread"])
        guard string(thread["id"]) == id else { throw YmuxError.message("Codex returned another thread") }
        let source = object(thread["source"])["subAgent"], spawn = object(object(source)["thread_spawn"])
        let parent = [string(thread["parentThreadId"]), string(spawn["parent_thread_id"])].first { !$0.isEmpty }
        let name = [string(spawn["agent_path"]), string(thread["agentNickname"]), string(spawn["agent_nickname"]), string(object(source)["other"]), string(source)].first { !$0.isEmpty }
        codexThreadFacts[id] = CodexThreadFacts(parent: parent, subagent: parent == nil && source == nil ? nil : name ?? "subagent", workspace: string(thread["cwd"]))
        return thread
    }
    /// The ymux agent whose conversation this thread is, or was before a `/clear`.
    private func agent(ofCodexThread id: String) -> Session? {
        if let i = sessionIndex(thread: id) { return state.sessions[i] }
        return state.sessions.first { !$0.isHistoryOnly && ($0.previousThreadIDs ?? []).contains(id) }
    }
    /// The thread, then each thread it was spawned from, up to a ymux agent's or one nobody
    /// spawned; nil when Codex can't say. A parent that is no longer loaded is read from disk.
    private func codexLineage(_ id: String, timeout: TimeInterval) async throws -> [String]? {
        var chain = [id]
        while let current = chain.last, agent(ofCodexThread: current) == nil {
            if codexThreadFacts[current] == nil {
                do { _ = try await readCodexThread(current, timeout: timeout) }
                catch where error is NothingDelivered { return nil }
            }
            guard let parent = codexThreadFacts[current]?.parent else { break }
            guard !chain.contains(parent) else { return nil }
            chain.append(parent)
        }
        return chain
    }
    /// The turns Codex runs now: all of them, or only those of `roots` (thread IDs) and the
    /// subagents under them, leaving out agents' own current turns. Throws when Codex can't
    /// list them. It works during a restart drain, when `thread/resume` doesn't.
    func runningCodexTurns(under roots: Set<String>? = nil, timeout: TimeInterval) async throws -> [CodexTurn] {
        let deadline = Date().addingTimeInterval(timeout)
        func remaining() -> TimeInterval { max(0.05, deadline.timeIntervalSinceNow) }
        guard let loaded = try await client.call("thread/loaded/list", [:], timeout: remaining())["data"] as? [String] else { throw YmuxError.message("This Codex can't list its running turns") }
        var waiting = loaded[...], turns: [CodexTurn] = [], failure: Error?
        @MainActor func look(_ id: String) async throws {
            if let roots {
                guard sessionIndex(thread: id) == nil, let chain = try await codexLineage(id, timeout: remaining()), !roots.isDisjoint(with: chain) else { return }
            }
            let thread = try await readCodexThread(id, timeout: remaining())
            guard string(object(thread["status"])["type"]) == "active" else { return }
            let owner = try await codexLineage(id, timeout: remaining())?.last.flatMap { agent(ofCodexThread: $0) }
            let facts = codexThreadFacts[id]
            var turn = CodexTurn(threadID: id, turnID: nil, sessionID: owner?.id, subagent: facts?.subagent, workspace: facts?.workspace ?? "", lastActivity: Self.codexTime(thread["updatedAt"]))
            do {
                let page = try await client.call("thread/turns/list", ["threadId": id, "limit": 1, "sortDirection": "desc", "itemsView": "notLoaded"], timeout: remaining())
                if let latest = (page["data"] as? [Object])?.first, string(latest["status"]) == "inProgress" {
                    turn.turnID = string(latest["id"])
                    if let started = Self.codexTime(latest["startedAt"]) { turn.lastActivity = max(turn.lastActivity ?? started, started) }
                }
            } catch where error is NothingDelivered {
                // An older Codex; ymux knows the agent's own turn.
                if owner?.threadID == id { turn.turnID = owner?.activeTurn }
            }
            turns.append(turn)
        }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<min(12, loaded.count) {
                group.addTask { @MainActor in
                    while failure == nil, let id = waiting.popFirst() {
                        do { try await look(id) }
                        // Unloaded since the list: it isn't running.
                        catch where error is NothingDelivered { continue }
                        catch { failure = failure ?? error }
                    }
                }
            }
        }
        if let failure { throw failure }
        // An agent's turns together, its own before its subagents', other clients' last.
        func key(_ t: CodexTurn) -> [String] { [t.sessionID == nil ? "1" : "0", t.sessionID ?? "", t.subagent ?? "", t.threadID] }
        return turns.sorted { key($0).lexicographicallyPrecedes(key($1)) }
    }
    private static func codexTime(_ value: Any?) -> Date? {
        (value as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
    }

    // MARK: Stopping

    struct SubagentStop { var stopped: [CodexTurn] = []; var running: [CodexTurn] = []; var checked = false }

    /// The threads an agent's subagents hang from.
    func codexRoots(_ s: Session) -> Set<String> {
        guard s.provider == .codex, !s.isHistoryOnly else { return [] }
        return Set([s.threadID] + (s.previousThreadIDs ?? [])).filter { !$0.isEmpty }
    }
    /// Interrupts the running turns under `roots`, at any depth, until two scans in a row find
    /// none or the deadline passes. Interrupt the parent's turn first, so it spawns no more.
    /// Each interrupt names the turn it means, so Codex refuses one for a turn that has ended.
    func stopSubagents(under roots: Set<String>, deadline: Date) async -> SubagentStop {
        var result = SubagentStop(), clean = 0
        guard !roots.isEmpty else { return result }
        while client.connected, deadline.timeIntervalSinceNow > 0 {
            guard let found = try? await runningCodexTurns(under: roots, timeout: deadline.timeIntervalSinceNow) else { break }
            result.checked = true; result.running = found
            if found.isEmpty {
                clean += 1
                if clean == 2 { break }
            } else {
                clean = 0
                var accepted: Set<String> = []
                await withTaskGroup(of: Void.self) { group in
                    for turn in found {
                        guard let turnID = turn.turnID else { continue }
                        group.addTask { @MainActor in
                            do { _ = try await self.client.call("turn/interrupt", ["threadId": turn.threadID, "turnId": turnID], timeout: max(0.05, deadline.timeIntervalSinceNow)) }
                            // In a drain Codex exits when its last turn ends, maybe before it replies (#445).
                            catch { guard self.hostDraining, !(error is NothingDelivered) else { return } }
                            accepted.insert(turn.threadID)
                        }
                    }
                }
                for turn in found where accepted.contains(turn.threadID) && !result.stopped.contains(where: { $0.threadID == turn.threadID }) { result.stopped.append(turn) }
                result.running = found.filter { !accepted.contains($0.threadID) }
            }
            try? await Task.sleep(nanoseconds: Self.subagentScanInterval)
        }
        return result
    }
    /// Interrupts the turn a restart drain waits for (#462): an agent's own turn with its
    /// subagents, or a subagent's with those under it. Another client's turn is left alone.
    public func interruptBlockingTurn(_ threadID: String) async throws {
        if let i = sessionIndex(thread: threadID) {
            try await interrupt(state.sessions[i].id)
        } else {
            guard let root = try await codexLineage(threadID, timeout: 5)?.last, agent(ofCodexThread: root) != nil else { throw YmuxError.message("This turn belongs to another Codex client. Stop it there.") }
            let result = await stopSubagents(under: [threadID], deadline: Date().addingTimeInterval(Self.subagentStopTimeout))
            if !result.running.isEmpty { throw YmuxError.message("Codex hasn't stopped \(Self.subagentNames(result.running)) yet. Try again.") }
            guard result.checked || hostDraining else { throw YmuxError.message("ymux couldn't reach Codex to stop this turn.") }
        }
        await checkDrain()
    }
    /// What `ymux_interrupt_worker` answers.
    static func interruptReport(_ outcome: InterruptOutcome, provider: AgentProvider) -> Object {
        let status = outcome.ownTurn ? "interruption requested"
            : !outcome.subagents.isEmpty ? "its own turn had already ended; its running subagents were interrupted"
            : !outcome.stillRunning.isEmpty ? "its own turn had already ended; Codex hasn't stopped its running subagents"
            : "nothing to interrupt: it has no running turn"
        var report: Object = ["status": status]
        if !outcome.subagents.isEmpty { report["subagents_interrupted"] = outcome.subagents }
        if !outcome.stillRunning.isEmpty { report["subagents_still_running"] = outcome.stillRunning }
        if provider == .codex, !outcome.checkedSubagents { report["note"] = "Codex couldn't list this agent's subagents, so one may still be running." }
        return report
    }
    static func subagentNames(_ turns: [CodexTurn]) -> String { turns.map { $0.subagent ?? "a subagent" }.joined(separator: ", ") }

    // MARK: Which agents have a subagent running

    /// Follows Codex's notifications for threads that aren't ymux agents' own. Every connection
    /// gets `thread/status/changed` for every thread. The quit question counts an agent whose
    /// own turn ended but whose subagent still works; nothing stops it before the user agrees.
    func noteCodexThread(_ method: String, _ p: Object) {
        guard ["thread/status/changed", "turn/started", "turn/completed", "thread/closed"].contains(method) else { return }
        if hostDraining, method != "turn/started" { Task { await checkDrain() } }
        let id = string(p["threadId"])
        guard !id.isEmpty, sessionIndex(thread: id) == nil else { return }
        let running = method == "turn/started" || (method == "thread/status/changed" && string(object(p["status"])["type"]) == "active")
        guard running else { runningSubagents[id] = nil; return }
        guard runningSubagents[id] == nil else { return }
        runningSubagents[id] = ""
        Task {
            let chain = try? await codexLineage(id, timeout: 10)
            guard runningSubagents[id] != nil else { return }
            // Unreadable: the thread's next news asks again.
            runningSubagents[id] = chain.map { $0.last.flatMap { agent(ofCodexThread: $0) }?.id ?? "" }
        }
    }
    /// Reads what runs in a Codex host that outlived the last connection, which sends no news of it.
    func findRunningSubagents() async {
        let roots = state.sessions.reduce(into: Set<String>()) { $0.formUnion(codexRoots($1)) }
        guard !roots.isEmpty, let turns = try? await runningCodexTurns(under: roots, timeout: 10) else { return }
        for turn in turns { runningSubagents[turn.threadID] = turn.sessionID ?? "" }
    }
    /// The agents with a running subagent.
    public var sessionsRunningSubagents: Set<String> { Set(runningSubagents.values).subtracting([""]) }
    func forgetCodexThreads() { runningSubagents = [:]; codexThreadFacts = [:]; drainTurns = nil }

    // MARK: A restart drain

    /// Reads which turns a restart drain waits for, and settles agents' turns that have ended
    /// although ymux never saw it: the last ymux quit before Codex's `turn/completed` arrived,
    /// and this one can't resume the thread until the host is gone (#462).
    func checkDrain() async {
        guard hostDraining, client.connected else { return }
        guard !checkingDrain else { drainCheckDue = true; return }
        checkingDrain = true
        defer { checkingDrain = false }
        repeat {
            drainCheckDue = false
            let turns = try? await runningCodexTurns(timeout: 10)
            guard hostDraining, client.connected else { return }
            if drainTurns != turns { drainTurns = turns }
            for s in state.sessions where s.provider == .codex && s.activeTurn != nil && !s.isHistoryOnly && !s.threadID.isEmpty && turns?.contains(where: { $0.threadID == s.threadID }) != true {
                _ = await settleEndedTurn(s)
            }
        } while drainCheckDue && hostDraining
        lastDrainCheck = Date()
    }
    /// Records how a turn ended from Codex's saved history, and reports it as a finished turn.
    /// Without proof (the thread is idle and this very turn is listed with its end) nothing
    /// changes. The restore after the restart finds the turn already reported.
    @discardableResult func settleEndedTurn(_ session: Session) async -> Bool {
        guard let turn = session.activeTurn, let thread = try? await readCodexThread(session.threadID, timeout: 10),
              ["idle", "notLoaded", "systemError"].contains(string(object(thread["status"])["type"])),
              let listed = try? await recentTurns(session) else { return false }
        let ended = ["completed", "failed", "interrupted"]
        guard let own = listed.first(where: { string($0["id"]) == turn }), ended.contains(string(own["status"])),
              let last = listed.last(where: { !Self.isCompactionOnly($0) }), ended.contains(string(last["status"])),
              let i = state.sessions.firstIndex(where: { $0.id == session.id }), state.sessions[i].threadID == session.threadID,
              state.sessions[i].activeTurn == turn, state.sessions[i].revision == session.revision else { return false }
        flushOutput()
        state.sessions[i].activeTurn = nil; state.sessions[i].activity = "Idle"
        if state.sessions[i].reportedTurnID != string(last["id"]) { state.sessions[i].unread = true }
        clearCodexTurnAttention(session.id, turn: turn)
        finishInboxWait(session.id, reason: "Turn ended")
        recordCompletion(sessionID: session.id, turn: last)
        state.sessions[i].updatedAt = Date()
        try? persist("session.reconciled")
        return true
    }
}
