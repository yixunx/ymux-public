import Foundation
import YmuxProtocol

/// Pi sends patches. Keep the currently active sections and tool definitions separately.
struct PiSystemPrompt {
    private var content = [String]()
    private var names = [String]()
    private(set) var sections = [String: String]()
    private(set) var tools = [String: String]()
    private(set) var changes = [String]()
    mutating func apply(_ message: Object) {
        let text = SessionFeed.resultText(message["content"])
        if !text.isEmpty { content.append(text) }
        var edits = [String]()
        // JSONSerialization returns an unordered dictionary. Follow Pi's built-in
        // section order and give extension sections a stable order after them.
        let patch = object(message["sections"])
        let standard = ["preamble", "tools", "rules", "docs", "addendum", "project_context", "skills", "model", "cwd"]
        for key in standard + patch.keys.filter({ !standard.contains($0) }).sorted() {
            guard let value = patch[key] else { continue }
            if let value = value as? String {
                if sections[key] == nil { names.append(key) }
                sections[key] = value
                edits.append(key)
            } else if value is NSNull {
                sections[key] = nil
                names.removeAll { $0 == key }
                edits.append("removed " + key)
            }
        }
        for tool in message["toolsRemoved"] as? [Any] ?? [] {
            let name = tool as? String ?? string(object(tool)["name"])
            tools[name] = nil
            edits.append("−" + name)
        }
        for tool in message["toolsAdded"] as? [Object] ?? [] {
            let name = string(tool["name"])
            tools[name] = jsonText(tool)
            edits.append("+" + name)
        }
        changes.append(edits.sorted().joined(separator: ", "))
        if changes.count > 32 { changes.removeFirst() }
    }
    var prompt: String { (content + names.compactMap { sections[$0] }).joined(separator: "\n\n") }
    var definitions: String { tools.keys.sorted().compactMap { tools[$0] }.joined(separator: "\n\n") }
}

@MainActor extension CallLedger {
    /// Number the full window before ranking additions. Keep timeline details out of the ring.
    func inspectionCalls(feed: [AgentFeedItem], additionsOnly: Bool) -> [InspectionCall] {
        var calls = self.calls
        var numbers = [String: Int](), counts = [String: Int]()
        if let first = calls.first { counts[first.turnID] = earlierInTurn }
        for i in calls.indices {
            let turn = calls[i].turnID
            if numbers[turn] == nil { numbers[turn] = earlierTurns + numbers.count + 1 }
            counts[turn, default: 0] += 1
            calls[i].turnNumber = numbers[turn]
            calls[i].callInTurn = counts[turn]
        }
        if additionsOnly {
            calls = Array(calls.filter { ($0.delta ?? 0) > 0 }
                .sorted { ($0.delta ?? 0) > ($1.delta ?? 0) }.prefix(6))
        }
        var items = [String: AgentFeedItem]()
        for item in feed where item.kind == .tool || item.kind == .background { items[item.id] = item }
        for i in calls.indices {
            guard let ids = calls[i].toolIDs, let names = calls[i].tools else { continue }
            calls[i].toolEntries = zip(ids, names).map { id, name in
                let item = items[id]
                // Use the same normalized tool names as the timeline (e.g. a Codex
                // commandExecution that reads a file, or a Claude replay's generic Tool).
                let label = (item?.text).flatMap { $0.isEmpty ? nil : String($0.prefix(80)) } ?? name
                return InspectionCallTool(id: id, name: label, title: item?.title.map { String($0.prefix(160)) },
                                          subtitle: item?.subtitle.map { String($0.prefix(512)) },
                                          outputBytes: item?.outputBytes ?? item?.output?.utf8.count,
                                          argumentBytes: item?.argumentBytes, canJump: item != nil)
            }
        }
        return calls
    }

    func claudeContext(_ data: Object) {
        guard let raw = data["rawMaxTokens"] as? Int, raw > 0 else { return }
        meter.ceiling = raw
        meter.compactAt = data["autoCompactThreshold"] as? Int
        var active = [InspectionFact](), deferred = [InspectionFact]()
        for category in data["categories"] as? [Object] ?? [] {
            guard let name = category["name"] as? String, let tokens = category["tokens"] as? Int, tokens > 0 else { continue }
            let fact = InspectionFact(name, tokens)
            if name.lowercased().contains("deferred") { deferred.append(fact) }
            else if !["free space", "autocompact buffer"].contains(name.lowercased()) { active.append(fact) }
        }
        var context = meter
        if let total = data["totalTokens"] as? Int {
            context.used = total
            context.basis = "Claude Code context summary"
            if meter.used == nil { meter.used = total }
        }
        breakdown = [.init("context", "breakdown", "Active context", "reported", meter: context, facts: active)]
        if !deferred.isEmpty { breakdown?.append(.init("context", "facts", "Deferred tools · excluded from usage", "reported", facts: deferred)) }
        channel.update(meter)
    }

    func piStats(_ data: Object) {
        let context = object(data["contextUsage"])
        if let ceiling = context["contextWindow"] as? Int ?? data["contextWindow"] as? Int { meter.ceiling = ceiling }
        if let used = context["tokens"] as? Int { meter.used = used }
        channel.update(meter)
    }
}

@MainActor extension Coordinator {
    public func inspectSession(_ request: SessionInspectRequest) async throws -> SessionInspection {
        let id = request.sessionID
        guard let session = view.session(id), session.threadID == request.threadID else {
            throw HostAPI.Failure(.notFound, "This conversation has changed.")
        }
        let log = ledger(id)
        let agent = (terminals as? AgentRuns)?.headless[id]
        var sections = [InspectionSection]()
        if session.provider == .codex, request.tab != "instructions", log.calls.isEmpty { await backfillCodex(session, log: log) }
        switch request.tab {
        case "context":
            if log.breakdown == nil, let claude = agent as? HeadlessClaude, claude.isRunning {
                let call = log.meter.callID
                if let data = try? await claude.contextSummary(), call == log.meter.callID { log.claudeContext(data) }
            }
            if let pi = agent as? HeadlessPi, pi.isRunning { await pi.refreshStats() }
            sections = log.breakdown ?? [.init("context", "facts", "Current context", log.meter.estimated == true ? "estimated" : "reported", meter: log.meter)]
            if session.provider == .pi {
                var bytes = [String: Int]()
                bytes["System"] = log.pi.prompt.utf8.count
                for item in liveOutput.feed(for: id).reversed() {
                    if item.kind == .compaction { break }
                    switch item.kind {
                    case .tool: bytes["Tools", default: 0] += (item.argumentBytes ?? 0) + (item.outputBytes ?? 0)
                    case .thought, .assistant, .user: bytes[item.kind.rawValue.capitalized, default: 0] += item.text.utf8.count
                    default: break
                    }
                }
                let facts = bytes.filter { $0.value > 0 }.map { InspectionFact($0.key, ($0.value + 3) / 4) }
                if !facts.isEmpty { sections.append(.init("context", "breakdown", "Visible messages · ~4 bytes/token", "estimated", facts: facts)) }
            }
            let additions = log.inspectionCalls(feed: liveOutput.feed(for: id), additionsOnly: true)
            if !additions.isEmpty { sections.append(.init("context", "ledger", "Largest additions", "estimated", calls: additions)) }
        case "calls":
            let calls = log.inspectionCalls(feed: liveOutput.feed(for: id), additionsOnly: false)
            sections = [.init("calls", "ledger", "Model calls", "observed", calls: calls, earlier: log.earlier)]
        case "instructions":
            let role = currentInstructions(session)
            if !role.isEmpty {
                var changed = false
                if let launch = claudeLaunchedSystemPrompt[id], launch.threadID == session.threadID {
                    changed = launch.digest != Self.contextDigest(terminalContext(session).text)
                } else if session.provider == .pi, let digest = session.claudeHeldContext?.digest {
                    changed = digest != Self.contextDigest(terminalContext(session).text)
                } else if let digest = agyACPSessions[id]?.appliedSystemPromptDigest {
                    changed = digest != agySystemPrompt(for: session).digest
                } else if session.provider == .codex, let digest = threadPolicies[session.threadID] ?? persistedCodexPolicyDigest(session) {
                    changed = digest != Self.fingerprint(role)
                }
                sections.append(.init("instructions", "document", "Role instructions", "observed", document: role,
                                      source: changed ? "ymux · Changed since this session started" : "ymux · current"))
            }
            if !log.pi.prompt.isEmpty {
                sections.append(.init("instructions", "document", "System prompt", "observed", document: log.pi.prompt, source: "Pi · reconstructed"))
            }
            if !log.pi.tools.isEmpty {
                sections.append(.init("instructions", "document", "Tool definitions", "observed", document: log.pi.definitions, source: "Pi · active"))
            }
            if log.pi.changes.count > 1 {
                sections.append(.init("instructions", "document", "Prompt changes", "observed", document: log.pi.changes.dropFirst().joined(separator: "\n"), source: "Pi"))
            }
            sections += log.documents.reversed()
        default: break
        }
        guard view.session(id)?.threadID == request.threadID, callLedgers[id] === log else {
            throw HostAPI.Failure(.notFound, "This conversation has changed.")
        }
        return SessionInspection(sections: sections)
    }
}

extension AgentFeedItem {
    mutating func measure(_ args: Object) {
        argumentBytes = jsonText(args).utf8.count
        if text == "read_file" {
            readOffset = args["offset"] as? Int
            readLimit = args["limit"] as? Int
        }
        if let requested = args["BypassSandbox"] as? Bool { bypassRequested = requested }
    }
}
