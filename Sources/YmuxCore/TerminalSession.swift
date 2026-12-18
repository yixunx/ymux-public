import Foundation

extension Coordinator {
    func stopTerminalRelays() {
        for relay in terminalRelays.values { relay.stop() }
        terminalRelays.removeAll()
    }
    public func terminalEndpoint(_ id: String) throws -> String {
        guard let relay = terminalRelays[id] else { throw YmuxError.message("Reconnect this terminal to prepare its session connection") }
        return relay.endpoint
    }
    func prepareTerminalRelay(_ id: String) async throws {
        if terminalRelays[id] != nil { return }
        let hostID = host.record?.instanceID
        let relay = try TerminalRelay(sessionID: id, token: host.token)
        relay.initializeResult = client.initializeResult
        relay.onRequest = { [weak self] method, params in
            guard let self else { throw YmuxError.message("ymux closed") }
            return try await self.terminalRequest(id, method: method, params: params)
        }
        relay.onRequestCompleted = { [weak self, weak relay] method in
            guard method == "thread/resume", let self else { return }
            // The coordinator may already own an unresolved question before the
            // terminal attaches. Replay it after the resume response is queued.
            for pending in self.attention where pending.sessionID == id {
                relay?.broadcast(["id": pending.wireID, "method": pending.method, "params": pending.params])
            }
        }
        relay.onResponse = { [weak self] body in
            guard let self, let wireID = body["id"],
                  self.attention.contains(where: { $0.sessionID == id && $0.id == jsonText(wireID) }) else { return }
            if let result = body["result"] { try? await self.client.respond(wireID, result: object(result)) }
            else { await self.client.reject(wireID, message: string(object(body["error"])["message"])) }
        }
        try await relay.start()
        // Another attach may have prepared this session while the listener started.
        guard terminalRelays[id] == nil else { relay.stop(); return }
        guard canStartWork, host.record?.instanceID == hostID else { relay.stop(); throw YmuxError.message("Codex connection changed while preparing the terminal") }
        terminalRelays[id] = relay
    }
    func relayNotification(_ method: String, _ params: Object) {
        let tid = string(params["threadId"]).isEmpty ? string(object(params["thread"])["id"]) : string(params["threadId"])
        for (id, relay) in terminalRelays {
            if method == "serverRequest/resolved" {
                guard attention.contains(where: { $0.sessionID == id && $0.id == jsonText(params["requestId"] ?? "") }) else { continue }
            } else if !tid.isEmpty {
                guard state.sessions.contains(where: { $0.id == id && $0.threadID == tid }) else { continue }
            }
            relay.broadcast(["method": method, "params": params])
        }
    }
    func terminalRequest(_ id: String, method: String, params: Object) async throws -> Object {
        guard client.connected, let session = state.sessions.first(where: { $0.id == id && !$0.archived }) else { throw YmuxError.message("Reconnect the active ymux session") }
        // Codex may start hidden ephemeral helpers (for example, history-title
        // generation). They are not /clear and must never replace this session.
        if method == "thread/start", params["ephemeral"] as? Bool == true {
            throw YmuxError.message("Auxiliary ephemeral threads are not supported by this session terminal")
        }
        if method == "thread/start" || method == "thread/fork" {
            return try await replaceTerminalThread(id, method: method, params: params)
        }
        if method == "thread/unsubscribe" {
            // A terminal detaches independently of the coordinator's subscription.
            return ["status": "unsubscribed"]
        }
        if ["thread/archive", "thread/unarchive", "thread/delete"].contains(method) {
            throw YmuxError.message("Use ymux session controls to archive or restore this session; its conversation is retained")
        }
        let tid = string(params["threadId"])
        guard tid.isEmpty || tid == session.threadID else { throw YmuxError.message("Select that conversation's session in ymux; this terminal belongs to \(session.title)") }
        var forwarded = params
        if method == "thread/resume" {
            guard tid == session.threadID, params["history"] == nil || params["history"] is NSNull,
                  params["path"] == nil || params["path"] is NSNull else { throw YmuxError.message("Resume this session through ymux") }
            if Self.hasInstructions(session) { forwarded["developerInstructions"] = currentInstructions(session) }
            if let choice = session.modelChoice { forwarded["model"] = choice.model; if !choice.effort.isEmpty { var config = object(forwarded["config"]); config["model_reasoning_effort"] = choice.effort; forwarded["config"] = config } }
            forwarded["cwd"] = session.workspace
        }
        var sendsPolicy = false
        if method == "thread/rollback" { forgetDeliveredContext(threadID: session.threadID) }
        if method == "turn/start" || method == "turn/steer" {
            try validateGoalSessionProject(session)
            (forwarded, sendsPolicy) = turnParameters(forwarded, session: session)
        }
        let offered = method == "turn/start" || method == "turn/steer"
            ? codexContextOffered(session, params: forwarded, sendsPolicy: sendsPolicy) : nil
        if method == "turn/start" {
            // Terminal input is explicit human input. Paused/completed goals
            // still fence manager dispatch and tools, not this conversation.
            guard canStartWork, !inFlight.contains(id), !switchingModels.contains(id), session.activity == "Idle", session.activeTurn == nil else { throw YmuxError.message("Wait for this session to finish or reconnect before starting a new turn") }
            let result = try await terminalTurn(id, params: forwarded)
            noteCodexContextAccepted(session, offered: offered, sendsPolicy: sendsPolicy, turnID: string(object(result["turn"])["id"]))
            return result
        }
        if method == "thread/resume" { await unloadingThreads[id]?.value }
        let result = try await client.call(method, forwarded, timeout: 120)
        if method == "thread/rollback", let index = state.sessions.firstIndex(where: { $0.id == session.id }) {
            invalidateApplicationContext(index, threadID: session.threadID, cause: .rolledBack)
        }
        if method == "turn/steer" {
            noteCodexContextAccepted(session, offered: offered, sendsPolicy: sendsPolicy,
                                     turnID: result["turnId"] as? String ?? session.activeTurn ?? "")
        }
        // Steering typed in the goal manager's or quick chat's terminal is the user's message too (#280, #303).
        if method == "turn/steer", recordDiscussionUserMessage(id, text: (params["input"] as? [Object] ?? []).filter { string($0["type"]) == "text" }.map { string($0["text"]) }.joined(separator: "\n"), typed: true) != nil { saveUI() }
        if method == "thread/resume" { deferredThreads.remove(id); reconcileObservedThread(object(result["thread"]), sessionID: id); try persist("terminal.resumed") }
        return result
    }
    private func terminalTurn(_ id: String, params: Object) async throws -> Object {
        guard let i = state.sessions.firstIndex(where: { $0.id == id }) else { throw YmuxError.message("Unknown session") }
        inFlight.insert(id); defer { inFlight.remove(id) }
        let text = (params["input"] as? [Object] ?? []).filter { string($0["type"]) == "text" }.map { string($0["text"]) }.joined(separator: "\n")
        state.sessions[i].revision += 1; state.sessions[i].intent = text.isEmpty ? "Direct terminal input (see conversation)" : text
        recordDiscussionUserMessage(id, text: text, typed: true)
        let receipt = ActionReceipt(sessionID: id, operation: "turn/start", detail: String(state.sessions[i].intent.prefix(500)))
        state.receipts.append(receipt); state.receipts = Array(state.receipts.suffix(300)); try persist("terminal.turn_requested")
        do {
            let result = try await client.call("turn/start", params, timeout: 120)
            if let i = state.sessions.firstIndex(where: { $0.id == id }), state.sessions[i].reportedTurnID != string(object(result["turn"])["id"]) {
                state.sessions[i].activeTurn = string(object(result["turn"])["id"]); state.sessions[i].activity = "Running"
                state.sessions[i].latestOutput = ""; state.sessions[i].updatedAt = Date()
            }
            if let r = state.receipts.firstIndex(where: { $0.id == receipt.id }) { state.receipts[r].state = "Accepted" }
            try persist("terminal.turn_accepted"); return result
        } catch {
            if let i = state.sessions.firstIndex(where: { $0.id == id }) { state.sessions[i].activity = "Unknown" }
            if let r = state.receipts.firstIndex(where: { $0.id == receipt.id }) { state.receipts[r].state = "Unknown" }
            try? persist("terminal.turn_unknown"); throw error
        }
    }
    static func terminalStartParameters(_ session: Session, requested: Object, model: String, effective: Object = [:], routing: String = "", localTasks: Bool = false) throws -> Object {
        // Preserve model choices and the current provider permission policy.
        // /clear must not fall back to the terminal default cwd=/ or permissions.
        var params = startParameters(session, model: model, routing: routing, localTasks: localTasks)
        for key in ["model", "modelProvider", "serviceTier", "config", "baseInstructions", "historyMode"] {
            if let value = requested[key], !(value is NSNull) { params[key] = value }
        }
        if let choice = session.modelChoice {
            params["model"] = choice.model
            if !choice.effort.isEmpty { var config = object(params["config"]); config["model_reasoning_effort"] = choice.effort; params["config"] = config }
        }
        for key in ["approvalPolicy", "approvalsReviewer", "runtimeWorkspaceRoots"] {
            if let value = effective[key], !(value is NSNull) { params[key] = value }
        }
        let profile = string(object(effective["activePermissionProfile"])["id"])
        if !profile.isEmpty {
            params.removeValue(forKey: "sandbox"); params["permissions"] = profile
        } else if let sandbox = effective["sandbox"] as? Object {
            switch string(sandbox["type"]) {
            case "readOnly": params["sandbox"] = "read-only"
            case "workspaceWrite": params["sandbox"] = "workspace-write"
            case "dangerFullAccess": params["sandbox"] = "danger-full-access"
            default: throw YmuxError.message("Codex cannot preserve this permission policy on a fresh thread; keep this conversation")
            }
            var config = object(params["config"])
            if string(sandbox["type"]) == "workspaceWrite" {
                for (wire, key) in [("networkAccess", "network_access"), ("writableRoots", "writable_roots"), ("excludeSlashTmp", "exclude_slash_tmp"), ("excludeTmpdirEnvVar", "exclude_tmpdir_env_var")] {
                    if let value = sandbox[wire] { config["sandbox_workspace_write." + key] = value }
                }
            }
            params["config"] = config
        }
        if hasInstructions(session) { params["developerInstructions"] = instructions(for: startedSession(session), routing: routing) }
        let tools = dynamicTools(for: session, localTasks: localTasks)
        if !tools.isEmpty { params["dynamicTools"] = tools }
        return params
    }
    func replaceTerminalThread(_ id: String, method: String, params: Object) async throws -> Object {
        guard canStartWork, !inFlight.contains(id), let before = state.sessions.first(where: { $0.id == id && !$0.archived }),
              before.activity == "Idle", before.activeTurn == nil, !attention.contains(where: { $0.sessionID == id }) else {
            throw YmuxError.message("Finish or reconcile this session's work before clearing its conversation")
        }
        if method == "thread/fork" {
            guard string(params["threadId"]) == before.threadID, params["path"] == nil || params["path"] is NSNull else { throw YmuxError.message("Fork only this ymux session's current conversation") }
        }
        inFlight.insert(id); defer { inFlight.remove(id) }
        // Reconcile provider state before replacing an apparently idle binding.
        let effective = try await refresh(id)
        guard let current = state.sessions.first(where: { $0.id == id }), current.threadID == before.threadID,
              current.revision == before.revision, current.activity == "Idle", current.activeTurn == nil else {
            throw YmuxError.message("Session changed; inspect it before clearing")
        }
        // A conversation that can't be saved to Past Sessions isn't replaced (#479).
        if method == "thread/start" { try keepCurrentConversation(id) }
        let preservingHandoff = current.handoffContext != nil && shouldStartBlankTerminal(current)
        let receipt = ActionReceipt(sessionID: id, operation: "terminal.\(method)", detail: "Previous thread: \(current.threadID)")
        state.receipts.append(receipt); state.receipts = Array(state.receipts.suffix(300)); try persist("terminal.thread_requested")
        do {
            var forwarded = try Self.terminalStartParameters(current, requested: params, model: state.settings.model, effective: effective, routing: routingInstructions(for: current), localTasks: offersLocalTasks)
            if method == "thread/fork" {
                forwarded.removeValue(forKey: "dynamicTools"); forwarded.removeValue(forKey: "historyMode")
                // A fork keeps its source's tools, so it keeps the instructions that match them.
                if Self.hasInstructions(current) { forwarded["developerInstructions"] = currentInstructions(current) }
                forwarded["threadId"] = current.threadID
                forwarded["deferGoalContinuation"] = true
                for key in ["beforeTurnId", "lastTurnId", "excludeTurns"] { if let value = params[key] { forwarded[key] = value } }
            }
            let result = try await client.call(method, forwarded, timeout: 120)
            // Do not let the terminal send work if the provider could not carry
            // the prior policy across. The empty candidate remains unbound.
            for key in ["sandbox", "approvalPolicy", "approvalsReviewer"] {
                if let prior = effective[key], let next = result[key], jsonText(prior) != jsonText(next) {
                    throw YmuxError.message("Codex changed \(key) while resetting; new conversation was not attached. Reconcile the existing session.")
                }
            }
            let thread = object(result["thread"]); let newID = string(thread["id"])
            if method == "thread/start" { notePolicy(Self.startedSession(current), threadID: newID, viaTurn: false) }
            guard !newID.isEmpty, newID != current.threadID, let i = state.sessions.firstIndex(where: { $0.id == id }), state.sessions[i].threadID == current.threadID else { throw YmuxError.message("Thread creation could not be reconciled") }
            var previous = state.sessions[i].previousThreadIDs ?? []; previous.append(current.threadID)
            state.sessions[i].previousThreadIDs = previous; state.sessions[i].threadID = newID
            state.sessions[i].threadStartedAt = Date()
            state.sessions[i].revision += 1
            if !preservingHandoff {
                state.sessions[i].intent = ""; state.sessions[i].latestOutput = ""; state.sessions[i].lastOutcome = ""
                if method == "thread/start" { state.sessions[i].handoffContext = nil }
            }
            // A new thread has this build's tools, also when it keeps a handoff (RV23-4); a fork keeps its source's.
            if method == "thread/start" { state.sessions[i].reviewToolRevision = Self.reviewToolRevision }
            // A fresh conversation starts the goal manager's or quick chat's discussion over (#280, #303); a fork continues it.
            if method == "thread/start" { clearSessionDiscussion(current) }
            state.sessions[i].reportedTurnID = method == "thread/fork" ? current.reportedTurnID : nil; state.sessions[i].activeTurn = nil
            state.sessions[i].updatedAt = Date()
            applyThread(thread, sessionID: id)
            if method == "thread/fork", let last = (thread["turns"] as? [Object])?.last, ["completed", "failed", "interrupted"].contains(string(last["status"])) {
               state.sessions[i].reportedTurnID = string(last["id"])
                state.sessions[i].lastOutcome = string(last["status"])
            }
            if let r = state.receipts.firstIndex(where: { $0.id == receipt.id }) { state.receipts[r].state = "Accepted"; state.receipts[r].detail += "; new thread: \(newID)" }
            try persist("terminal.thread_replaced")
            // The old conversation stays on disk; nothing uses it now (#235).
            releaseThread(current.threadID)
            terminalRelays[id]?.broadcast(["method": "thread/started", "params": ["thread": thread]])
            return result
        } catch {
            if let i = state.sessions.firstIndex(where: { $0.id == id }) { state.sessions[i].activity = "Unknown"; state.sessions[i].lastOutcome = "Conversation reset needs reconciliation: \(error.localizedDescription)" }
            if let r = state.receipts.firstIndex(where: { $0.id == receipt.id }) { state.receipts[r].state = "Unknown" }
            try? persist("terminal.thread_unknown"); throw error
        }
    }
}
