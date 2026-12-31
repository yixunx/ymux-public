import Foundation
import YmuxProtocol

/// Chat UI builds the timeline for Claude Code, Codex and Pi from each provider's protocol
/// (HeadlessAgents.swift), starting when the conversation is first displayed.
@MainActor final class SessionFeed {
    let sessionID: String
    var threadID: String
    var items: [AgentFeedItem] = []
    var steps: [AgentFeedStep] = []
    var activeStatus: String?
    var outputs = AgyBoundedToolOutputStore()
    var compactionInput: (itemID: String, tokens: Int)?
    /// Calls that haven't returned: item ID → what the panel says meanwhile.
    var running: [(id: String, label: String)] = []
    /// Live events that arrived while history was being read; they come after it.
    var held: [() -> Void]? = nil
    var flushTask: Task<Void, Never>?
    /// Claude Code: blocks seen of each API message, which arrives one block at a time.
    private var blocks: [String: Int] = [:]

    init(sessionID: String, threadID: String) { self.sessionID = sessionID; self.threadID = threadID }

    static let itemLimit = 400

    func upsert(_ item: AgentFeedItem) {
        if let at = items.lastIndex(where: { $0.id == item.id }) {
            var next = item
            next.timestamp = items[at].timestamp; next.timestampKnown = items[at].timestampKnown
            next.output = item.output ?? items[at].output
            next.arguments = item.arguments ?? items[at].arguments
            next.diffOld = item.diffOld ?? items[at].diffOld; next.diffNew = item.diffNew ?? items[at].diffNew
            let old = items[at]
            next.argumentBytes = next.argumentBytes ?? old.argumentBytes
            next.outputBytes = next.outputBytes ?? old.outputBytes
            next.exitCode = next.exitCode ?? old.exitCode
            next.durationMs = next.durationMs ?? old.durationMs
            next.contextDelta = next.contextDelta ?? old.contextDelta
            next.contextDeltaTools = next.contextDeltaTools ?? old.contextDeltaTools
            next.decision = next.decision ?? old.decision
            next.readOffset = next.readOffset ?? old.readOffset
            next.readLimit = next.readLimit ?? old.readLimit
            next.bypassRequested = next.bypassRequested ?? old.bypassRequested
            items[at] = next
        } else {
            items.append(item)
            if items.count > Self.itemLimit { items.removeFirst(items.count - Self.itemLimit) }
        }
        if item.kind == .tool || item.kind == .background {
            running.removeAll { $0.id == item.id }
            if item.toolStatus == .inProgress || item.toolStatus == .pending { running.append((item.id, Self.label(item))) }
        }
    }
    /// Adds streamed text to its block, which starts with it.
    func stream(_ text: String, id: String, kind: AgentFeedItem.Kind) {
        guard !text.isEmpty else { return }
        if let at = items.lastIndex(where: { $0.id == id }) { items[at].text += text }
        else { upsert(AgentFeedItem(id: id, kind: kind, text: text, title: kind == .thought ? "Thinking" : nil, timestampKnown: true)) }
        activeStatus = kind == .thought ? "Thinking…" : "Responding…"
    }
    func settle() {
        for at in items.indices where items[at].toolStatus == .inProgress || items[at].toolStatus == .pending { items[at].toolStatus = .cancelled }
        running = []; activeStatus = nil
    }
    static func label(_ item: AgentFeedItem) -> String {
        switch item.text {
        case "run_command": "Running command…"
        case "edit_file", "write_file": "Editing \((item.diffPath ?? item.subtitle ?? "").split(separator: "/").last.map(String.init) ?? "file")…"
        case "read_file": "Reading file…"
        default: "Running \(item.title ?? "tool")…"
        }
    }

    // MARK: Building items

    /// A tool's output as the panel keeps it: a preview, and the whole text to open if it was cut.
    func setOutput(_ text: String, on item: inout AgentFeedItem) {
        item.outputBytes = text.utf8.count
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard text.count > Coordinator.agyToolOutputLimit else { item.output = text; return }
        item.output = String(text.prefix(Coordinator.agyToolOutputLimit))
        item.outputTruncated = true; item.outputTotalChars = text.count
        outputs.store(text, for: item.id)
    }
    /// Keep the wire text. The panel folds application context after all chunks arrive.
    static func userText(_ raw: String) -> String {
        raw.allSatisfy(\.isWhitespace) ? "" : raw
    }
    /// The two sides of a unified diff's hunks: the panel compares them again itself.
    static func sides(ofDiff diff: String) -> (old: String, new: String) {
        var old: [Substring] = [], new: [Substring] = []
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            switch line.first {
            case "@": if !old.isEmpty || !new.isEmpty { old.append("⋯"); new.append("⋯") }
            case "-" where !line.hasPrefix("--- "): old.append(line.dropFirst())
            case "+" where !line.hasPrefix("+++ "): new.append(line.dropFirst())
            case " ": old.append(line.dropFirst()); new.append(line.dropFirst())
            default: break
            }
        }
        return (old.joined(separator: "\n"), new.joined(separator: "\n"))
    }
    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
}

@MainActor extension Coordinator {
    /// Runs `change` on the feed the panel opened, after any history that's still being read.
    func feed(_ id: String, _ change: @escaping (SessionFeed) -> Void) {
        guard let feed = sessionFeeds[id] else { return }
        if feed.held != nil { feed.held?.append { change(feed) }; return }
        change(feed); scheduleFeed(feed)
    }
    func scheduleFeed(_ feed: SessionFeed) {
        guard feed.flushTask == nil else { return }
        feed.flushTask = Task { @MainActor [weak self, weak feed] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard let self, let feed else { return }
            feed.flushTask = nil; self.publishFeed(feed)
        }
    }
    func publishFeed(_ feed: SessionFeed) {
        guard sessionFeeds[feed.sessionID] === feed else { return }
        let status = feed.running.last?.label ?? feed.activeStatus
        liveOutput.setFeed(feed.items, steps: feed.steps, activeStatus: .some(status), for: feed.sessionID)
    }
    func finishFeedHistory(_ feed: SessionFeed, items: [AgentFeedItem]?) {
        if let items { feed.items = Array(items.suffix(SessionFeed.itemLimit)) }
        let held = feed.held ?? []; feed.held = nil
        for change in held { change() }
        publishFeed(feed)
    }
    /// Forgets what the panel has and reads it again.
    public func reloadSessionFeed(_ id: String) async {
        sessionFeeds[id] = nil; await loadSessionFeed(id)
    }
    /// The panel opened: reads the conversation so far, then follows it.
    func openSessionFeed(_ session: Session) async {
        if let existing = sessionFeeds[session.id], existing.threadID == session.threadID { return }
        let feed = SessionFeed(sessionID: session.id, threadID: session.threadID)
        feed.held = []; sessionFeeds[session.id] = feed
        switch session.provider {
        case .codex: await loadCodexFeed(session, feed)
        case .pi: await loadPiFeed(session, feed)
        default: await loadClaudeFeed(session, feed)
        }
    }

    // MARK: Codex

    func loadCodexFeed(_ session: Session, _ feed: SessionFeed) async {
        var rows: [Object] = [], cursor: String?
        repeat {
            var params: Object = ["threadId": session.threadID, "limit": Self.itemPageSize, "sortDirection": "desc"]
            if let cursor { params["cursor"] = cursor }
            guard let page = try? await client.call("thread/items/list", params, timeout: 60) else { break }
            rows += (page["data"] as? [Object] ?? []).map { object($0["item"]) }
            cursor = page["nextCursor"] as? String
        } while cursor != nil && rows.count < SessionFeed.itemLimit
        finishFeedHistory(feed, items: rows.reversed().flatMap { codexFeedItems($0, feed: feed) })
    }
    func noteCodexFeed(_ id: String, _ method: String, _ p: Object) {
        switch method {
        case "turn/started": ledger(id).begin(string(object(p["turn"])["id"]))
        case "turn/completed": finishCalls(id, durationMs: object(p["turn"])["durationMs"] as? Int)
        case "thread/tokenUsage/updated":
            let log = ledger(id), turn = p["turnId"] as? String ?? log.turn
            if turn != log.turn { log.begin(turn) }
            if let call = InspectionCall(codex: object(p["tokenUsage"]), turn: turn) {
                recordCall(call, for: id)
                if let feed = sessionFeeds[id], let before = feed.compactionInput, call.prompt > 0 {
                    feed.compactionInput = nil
                    self.feed(id) { feed in
                        if let i = feed.items.lastIndex(where: { $0.id == before.itemID }) {
                            let counts = Self.formatCompactionSubtitle(previousTokens: before.tokens, newTokens: call.prompt)
                            feed.items[i].subtitle = counts.map { "Adjacent inputs · " + $0 }
                        }
                    }
                }
            }
        case "item/completed":
            let item = object(p["item"]), type = string(item["type"])
            if ["userMessage", "hookPrompt", "contextCompaction"].contains(type) { ledger(id).interrupt() }
            if ["commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "webSearch", "imageView"].contains(type) {
                ledger(id).tool(string(item["id"]), item["tool"] as? String ?? type)
            }
        case "hook/started", "hook/completed": ledger(id).interrupt()
        case "item/autoApprovalReview/completed":
            let review = object(p["review"])
            if let target = p["targetItemId"] as? String, let decision = review["status"] as? String {
                let log = ledger(id)
                if log.pendingReviews.count >= 400 { log.pendingReviews.removeAll() }
                let value = FeedDecision(decision, source: p["decisionSource"] as? String ?? "Auto review",
                                         reason: review["rationale"] as? String, risk: review["riskLevel"] as? String)
                log.pendingReviews[target] = value
                feed(id) { feed in
                    if let i = feed.items.lastIndex(where: { $0.id == target && $0.toolStatus != .inProgress }) { feed.items[i].decision = value }
                }
            }
        default: break
        }
        guard sessionFeeds[id] != nil else { return }
        switch method {
        case "item/started", "item/completed":
            let item = object(p["item"])
            if string(item["type"]) == "contextCompaction", let before = ledger(id).meter.used {
                sessionFeeds[id]?.compactionInput = (string(item["id"]), before)
            }
            feed(id) { [weak self] feed in
                guard let self else { return }
                for shown in self.codexFeedItems(item, feed: feed) { feed.upsert(shown) }
                if string(item["type"]) == "reasoning", method == "item/started" { feed.activeStatus = "Thinking…" }
            }
        case "item/agentMessage/delta": feed(id) { $0.stream(string(p["delta"]), id: string(p["itemId"]), kind: .assistant) }
        case "item/reasoning/summaryTextDelta": feed(id) { $0.stream(string(p["delta"]), id: string(p["itemId"]), kind: .thought) }
        case "item/commandExecution/outputDelta":
            feed(id) { feed in
                guard let at = feed.items.lastIndex(where: { $0.id == string(p["itemId"]) }) else { return }
                feed.items[at].output = String(((feed.items[at].output ?? "") + string(p["delta"])).suffix(Coordinator.agyToolOutputLimit))
            }
        case "turn/plan/updated":
            feed(id) { feed in
                feed.steps = (p["plan"] as? [Object] ?? []).enumerated().map { at, row in
                    AgentFeedStep(id: "plan-\(at)", title: string(row["step"]), status: ["completed": .done, "inProgress": .inProgress][string(row["status"])] ?? .pending)
                }
            }
        case "turn/started": feed(id) { feed in
            if Self.agyStepsAreAllTerminal(feed.steps) { feed.steps = [] }
            feed.activeStatus = nil
        }
        case "turn/completed": feed(id) { $0.settle() }
        default: break
        }
    }
    /// `/bin/zsh -lc 'git status'` → `git status`.
    nonisolated static func shellCommand(_ command: String) -> String {
        guard let range = command.range(of: #"^\S*/?(zsh|bash|sh) -l?c "#, options: .regularExpression) else { return command }
        let rest = String(command[range.upperBound...])
        guard rest.count > 1, let quote = rest.first, quote == rest.last, quote == "'" || quote == "\"" else { return rest }
        let inner = String(rest.dropFirst().dropLast())
        return quote == "'" ? inner.replacingOccurrences(of: #"'\''"#, with: "'").replacingOccurrences(of: #"'"'"'"#, with: "'")
            : inner.replacingOccurrences(of: #"\""#, with: "\"").replacingOccurrences(of: #"\$"#, with: "$")
    }
    func codexFeedItems(_ item: Object, feed: SessionFeed) -> [AgentFeedItem] {
        let id = string(item["id"]), started = item["startedAtMs"] as? Double
        var shown = AgentFeedItem(id: id, kind: .tool, timestamp: started.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date(), timestampKnown: started != nil || feed.held == nil)
        shown.durationMs = item["durationMs"] as? Int
        shown.exitCode = item["exitCode"] as? Int
        shown.decision = callLedgers[feed.sessionID]?.pendingReviews[id]
        if let args = item["arguments"] as? Object { shown.measure(args) }
        shown.toolStatus = ["inProgress": .inProgress, "failed": .failed, "declined": .cancelled][string(item["status"])] ?? .completed
        switch string(item["type"]) {
        case "userMessage":
            shown.kind = .user; shown.toolStatus = nil; shown.text = SessionFeed.userText(Self.userText(item))
            return shown.text.isEmpty ? [] : [shown]
        case "agentMessage", "plan":
            shown.kind = .assistant; shown.toolStatus = nil; shown.text = string(item["text"])
            return shown.text.isEmpty ? [] : [shown]
        case "reasoning":
            shown.kind = .thought; shown.toolStatus = nil; shown.title = "Thinking"
            shown.text = (item["summary"] as? [String] ?? []).joined(separator: "\n\n")
            return shown.text.isEmpty ? [] : [shown]
        case "commandExecution":
            let command = Self.shellCommand(string(item["command"])), actions = item["commandActions"] as? [Object] ?? []
            if actions.count == 1, string(actions[0]["type"]) == "read" {
                shown.text = "read_file"; shown.title = "Read " + string(actions[0]["name"]); shown.subtitle = string(actions[0]["path"])
            } else {
                shown.text = "run_command"; shown.title = command.split(separator: "\n").first.map(String.init) ?? command
            }
            shown.measure(["command": string(item["command"]), "cwd": string(item["cwd"])])
            shown.arguments = "command: " + command + "\ncwd: " + string(item["cwd"])
            if let code = item["exitCode"] as? Int, code != 0 { shown.toolStatus = .failed }
            if let output = item["aggregatedOutput"] as? String { feed.setOutput(output, on: &shown) }
            return [shown]
        case "fileChange":
            return (item["changes"] as? [Object] ?? []).enumerated().map { at, change in
                var row = shown
                let path = string(change["path"]), kind = string(object(change["kind"])["type"]), diff = string(change["diff"])
                row.id = at == 0 ? id : id + "#\(at)"
                row.text = kind == "add" ? "write_file" : "edit_file"; row.title = (kind == "add" ? "Write " : "Edit ") + SessionFeed.name(path)
                row.diffPath = path; row.subtitle = path
                switch kind {
                case "add": row.diffNew = diff
                case "delete": row.diffOld = diff; row.diffNew = ""
                default: (row.diffOld, row.diffNew) = { ($0.old, $0.new) }(SessionFeed.sides(ofDiff: diff))
                }
                return row
            }
        case "mcpToolCall":
            shown.text = "call_mcp_tool"; shown.title = string(item["tool"]); shown.subtitle = string(item["server"])
            shown.arguments = Self.formatToolArguments(object(item["arguments"]), toolName: shown.text)
            let content = object(item["result"])["content"] as? [Object] ?? []
            if !content.isEmpty || item["error"] is Object {
                feed.setOutput(content.map { string($0["text"]) }.filter { !$0.isEmpty }.joined(separator: "\n") + string(object(item["error"])["message"]), on: &shown)
            }
            return [shown]
        case "dynamicToolCall":
            shown.text = "call_mcp_tool"; shown.title = string(item["tool"]); shown.subtitle = string(item["tool"]).hasPrefix("ymux_") ? "ymux" : string(item["namespace"])
            shown.arguments = Self.formatToolArguments(object(item["arguments"]), toolName: shown.text)
            if item["success"] as? Bool == false { shown.toolStatus = .failed }
            if let content = item["contentItems"] as? [Object] { feed.setOutput(content.map { string($0["text"]) }.joined(separator: "\n"), on: &shown) }
            return [shown]
        case "collabAgentToolCall":
            shown.kind = .background; shown.text = "invoke_subagent"; shown.title = string(item["tool"]); shown.subtitle = String(string(item["prompt"]).prefix(120))
            return [shown]
        case "webSearch":
            shown.text = "search_web"; shown.title = "Web search"; shown.subtitle = string(item["query"]); return [shown]
        case "imageView":
            let path = string(item["path"]); shown.text = "read_file"; shown.title = "Read " + SessionFeed.name(path); shown.subtitle = path; return [shown]
        case "contextCompaction":
            shown.kind = .compaction; shown.toolStatus = nil; shown.title = "Context compacted"; return [shown]
        default: return []
        }
    }

    // MARK: Claude Code

    func loadClaudeFeed(_ session: Session, _ feed: SessionFeed) async {
        let thread = session.threadID, workspace = session.workspace, projects = claudeProjectsDirectory
        let rows = await Task.detached { UncheckedObject(["rows": Self.claudeTranscriptURL(threadID: thread, workspace: workspace, projects: projects).map { SessionFeed.claudeHistory($0) } ?? []]) }.value
        guard sessionFeeds[session.id] === feed else { return }
        let history = rows.value["rows"] as? [Object] ?? []
        let log = ledger(session.id)
        let backfill = log.calls.isEmpty
        for row in history {
            feed.addClaudeRow(row)
            if backfill { log.claudeHistory(row) }
        }
        // A call the last process never finished isn't running now.
        if view.session(session.id)?.activeTurn == nil { feed.settle() }
        finishFeedHistory(feed, items: feed.items)
    }

    // MARK: Pi

    /// Pi gives its history over the protocol, so it needs its process.
    func loadPiFeed(_ session: Session, _ feed: SessionFeed) async {
        try? await ensureTerminalCLI(session.id)
        guard let agent = (terminals as? AgentRuns)?.headless[session.id] as? HeadlessPi else { finishFeedHistory(feed, items: nil); return }
        agent.askForHistory()
    }
}

extension SessionFeed {
    /// The last rows of a Claude Code history file; a long conversation's has tens of megabytes.
    nonisolated static func claudeHistory(_ url: URL, limit: Int = 6_000_000) -> [Object] {
        guard let file = try? FileHandle(forReadingFrom: url), let size = try? file.seekToEnd() else { return [] }
        defer { try? file.close() }
        let start = size > UInt64(limit) ? size - UInt64(limit) : 0
        guard (try? file.seek(toOffset: start)) != nil, let data = try? file.readToEnd() else { return [] }
        return data.split(separator: 10).dropFirst(start > 0 ? 1 : 0).compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? Object }
    }
    /// The ID of the main conversation's last message.
    nonisolated static func lastClaudeRow(_ url: URL) -> String {
        string(claudeHistory(url, limit: 2_000_000).last { ["user", "assistant"].contains(string($0["type"])) && $0["isSidechain"] as? Bool != true }?["uuid"])
    }
    nonisolated static func resultText(_ content: Any?) -> String {
        content as? String ?? (content as? [Object] ?? []).map { string($0["type"]) == "image" ? "[image]" : string($0["text"]) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
    private static func date(_ row: Object) -> Date? { (row["timestamp"] as? String).flatMap { try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) } }
    func beginTurn() {
        if Coordinator.agyStepsAreAllTerminal(steps) { steps = [] }
        activeStatus = "Thinking…"
    }

    /// One message, as Claude Code's stream and its history file both have it. The same message gets the same
    /// ID from either, so history read while a turn runs doesn't show twice.
    func addClaudeRow(_ row: Object) {
        guard row["isSidechain"] as? Bool != true, string(row["parent_tool_use_id"]).isEmpty else { return }
        let message = object(row["message"]), key = string(row["uuid"]), date = Self.date(row) ?? Date()
        func add(_ item: AgentFeedItem) { var item = item; item.timestamp = date; item.timestampKnown = true; upsert(item) }
        switch string(row["type"]) {
        case "assistant":
            let id = string(message["id"])
            for block in message["content"] as? [Object] ?? [] {
                let at = blocks[id, default: 0]; blocks[id] = at + 1
                switch string(block["type"]) {
                case "text" where !string(block["text"]).isEmpty: add(AgentFeedItem(id: "\(id)#\(at)", kind: .assistant, text: string(block["text"])))
                case "thinking" where !string(block["thinking"]).isEmpty: add(AgentFeedItem(id: "\(id)#\(at)", kind: .thought, text: string(block["thinking"]), title: "Thinking"))
                case "tool_use": activeStatus = nil; add(Self.claudeCall(string(block["name"]), id: string(block["id"]), input: object(block["input"]))); note(steps: string(block["name"]), object(block["input"]))
                default: break
                }
            }
        case "user":
            guard row["isMeta"] as? Bool != true, row["isCompactSummary"] as? Bool != true, row["isSynthetic"] as? Bool != true else { return }
            let content = message["content"], parts = content as? [Object] ?? []
            for block in parts where string(block["type"]) == "tool_result" {
                let tool = string(block["tool_use_id"])
                setResult(tool, Self.resultText(block["content"]), done: true, failed: block["is_error"] as? Bool == true)
                if let i = items.lastIndex(where: { $0.id == tool }) {
                    let matched = (row["tool_result_meta"] as? [Object])?.first { string($0["id"]) == tool }
                    let meta = matched ?? object(row["tool_result_meta"] ?? block["tool_result_meta"])
                    let permission = object(meta["permission_decision"])
                    if let decision = permission["decision"] as? String {
                        let reason = items[i].decision?.reason ?? permission["reason_type"] as? String
                        items[i].decision = FeedDecision(decision, source: permission["source"] as? String, reason: reason)
                    }
                    if items[i].hasKnownTimestamp, Self.date(row) != nil || row["timestamp"] == nil {
                        items[i].durationMs = max(0, Int(date.timeIntervalSince(items[i].timestamp) * 1000))
                    }
                }
            }
            var text = content as? String ?? parts.filter { string($0["type"]) == "text" }.map { string($0["text"]) }.joined(separator: "\n")
            if parts.contains(where: { string($0["type"]) == "image" }) { text += text.isEmpty ? "[image]" : "\n[image]" }
            if let item = Self.claudeUserText(text, id: key) { add(item) }
        case "attachment":
            // A message taken into a running turn.
            let queued = object(row["attachment"])
            if string(queued["type"]) == "queued_command", string(queued["commandMode"]) == "prompt", queued["isMeta"] as? Bool != true,
               let item = Self.claudeUserText(string(queued["prompt"]), id: string(queued["source_uuid"]).isEmpty ? key : string(queued["source_uuid"])) { add(item) }
        case "system" where string(row["subtype"]) == "compact_boundary":
            let about = object(row["compact_metadata"]).merging(object(row["compactMetadata"])) { $1 }
            let before = about["pre_tokens"] as? Int ?? about["preTokens"] as? Int, after = about["post_tokens"] as? Int ?? about["postTokens"] as? Int
            let counts = before.flatMap { before in after.flatMap { Coordinator.formatCompactionSubtitle(previousTokens: before, newTokens: $0) } }
            let partial = before.map { "Before " + ContextUsage.label($0) } ?? after.map { "After " + ContextUsage.label($0) }
            let details = [counts ?? partial, about["trigger"] as? String].compactMap { $0 }.joined(separator: " · ")
            add(AgentFeedItem(id: key, kind: .compaction, title: "Context compacted", subtitle: details))
        default: break
        }
    }
    /// The user's message, what a slash command printed, or nil for what Claude Code wrote for the model.
    private static func claudeUserText(_ raw: String, id: String) -> AgentFeedItem? {
        func field(_ name: String) -> String? {
            guard let from = raw.range(of: "<\(name)>"), let to = raw.range(of: "</\(name)>", range: from.upperBound..<raw.endIndex) else { return nil }
            return raw[from.upperBound..<to.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let command = field("command-name") { return AgentFeedItem(id: id, kind: .user, text: [command, field("command-args") ?? ""].filter { !$0.isEmpty }.joined(separator: " ")) }
        if let printed = field("local-command-stdout") { return printed.isEmpty ? nil : AgentFeedItem(id: id, kind: .status, text: printed) }
        if raw.hasPrefix("<task-notification>") { return AgentFeedItem(id: id, kind: .status, text: field("summary") ?? "A background task finished") }
        let text = userText(raw)
        return text.isEmpty || text.hasPrefix("<") || text.hasPrefix("[Request interrupted") ? nil : AgentFeedItem(id: id, kind: .user, text: text)
    }
    private func note(steps tool: String, _ input: Object) {
        guard tool == "TodoWrite" else { return }
        steps = (input["todos"] as? [Object] ?? []).enumerated().map { at, row in
            AgentFeedStep(id: "todo-\(at)", title: string(row["content"]), status: ["completed": .done, "in_progress": .inProgress][string(row["status"])] ?? .pending)
        }
    }
    func setResult(_ id: String, _ text: String, done: Bool, failed: Bool) {
        guard var item = items.last(where: { $0.id == id }) else { return }
        if done { item.toolStatus = failed ? .failed : .completed; activeStatus = "Thinking…" }
        setOutput(text, on: &item); upsert(item)
    }
    static func claudeToolName(_ tool: String) -> String {
        switch tool {
        case "Bash": return "run_command"
        case "Read": return "read_file"
        case "Edit": return "edit_file"
        case "Write": return "write_file"
        case "WebSearch": return "search_web"
        case let name where name.hasPrefix("mcp__"): return "call_mcp_tool"
        default: return tool.isEmpty ? "Tool" : tool
        }
    }
    static func claudeCall(_ tool: String, id: String, input: Object) -> AgentFeedItem {
        var item = AgentFeedItem(id: id, kind: .tool, text: claudeToolName(tool), title: tool, toolStatus: .inProgress)
        let path = [input["file_path"], input["notebook_path"], input["path"]].map(string).first { !$0.isEmpty } ?? ""
        switch tool {
        case "Bash": item.text = "run_command"; item.title = string(input["description"]).isEmpty ? "Run command" : string(input["description"]); item.subtitle = string(input["command"])
        case "Read": item.text = "read_file"; item.title = "Read " + name(path); item.subtitle = path
        case "Edit":
            item.text = "edit_file"; item.title = "Edit " + name(path); item.subtitle = path; item.diffPath = path
            item.diffOld = string(input["old_string"]); item.diffNew = string(input["new_string"])
        case "Write": item.text = "write_file"; item.title = "Write " + name(path); item.subtitle = path; item.diffPath = path; item.diffNew = string(input["content"])
        case "WebSearch": item.text = "search_web"; item.title = "Web search"; item.subtitle = string(input["query"])
        case "WebFetch": item.title = "Open a web page"; item.subtitle = string(input["url"])
        case "Grep", "Glob": item.subtitle = string(input["pattern"])
        case "Skill": item.subtitle = string(input["skill"])
        case "ToolSearch": item.title = "Load tools"; item.subtitle = string(input["query"])
        case "AskUserQuestion": item.title = "Question"; item.subtitle = string((input["questions"] as? [Object])?.first?["question"])
        case "Agent", "Task": item.kind = .background; item.title = string(input["description"]).isEmpty ? "Subagent" : string(input["description"]); item.subtitle = string(input["subagent_type"])
        case let tool where tool.hasPrefix("mcp__"):
            let parts = tool.dropFirst(5).components(separatedBy: "__")
            item.text = "call_mcp_tool"; item.subtitle = parts.first; item.title = parts.dropFirst().joined(separator: "__")
        default: break
        }
        item.measure(input)
        item.arguments = Coordinator.formatToolArguments(input, toolName: item.text, hasDiff: item.diffNew != nil)
        return item
    }

    // MARK: Pi

    func addPiMessage(_ message: Object, id: String = UUID().uuidString) {
        let sent = (message["timestamp"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        func add(_ item: AgentFeedItem) { var item = item; if let sent { item.timestamp = sent }; item.timestampKnown = true; upsert(item) }
        let parts = message["content"] as? [Object] ?? [["type": "text", "text": string(message["content"])]]
        switch string(message["role"]) {
        case "user":
            let text = Self.userText(Self.resultText(parts))
            if !text.isEmpty { add(AgentFeedItem(id: id, kind: .user, text: text)) }
        case "assistant":
            for (at, part) in parts.enumerated() {
                switch string(part["type"]) {
                case "text" where !string(part["text"]).isEmpty: add(AgentFeedItem(id: "\(id)#\(at)", kind: .assistant, text: string(part["text"])))
                case "thinking" where !string(part["thinking"]).isEmpty: add(AgentFeedItem(id: "\(id)#\(at)", kind: .thought, text: string(part["thinking"]), title: "Thinking"))
                case "toolCall": addPiCall(string(part["name"]), id: string(part["id"]), input: object(part["arguments"]), sent: sent)
                default: break
                }
            }
            if let error = message["errorMessage"] as? String, string(message["stopReason"]) == "error" { add(AgentFeedItem(id: id + "#error", kind: .status, text: error, title: "Error")) }
        case "toolResult": setPiResult(string(message["toolCallId"]), message, done: true, failed: message["isError"] as? Bool == true)
        default: break
        }
    }
    func addPiCall(_ tool: String, id: String, input: Object, sent: Date? = nil) {
        guard !items.contains(where: { $0.id == id }) else { return }
        func upsert(_ item: AgentFeedItem) { var item = item; item.measure(input); if let sent { item.timestamp = sent }; item.timestampKnown = true; self.upsert(item) }
        // Pi's own tools are Claude Code's under lower-case names.
        let path = string(input["path"])
        switch tool {
        case "bash": upsert(Self.claudeCall("Bash", id: id, input: input))
        case "read": upsert(Self.claudeCall("Read", id: id, input: ["file_path": path]))
        case "write": upsert(Self.claudeCall("Write", id: id, input: ["file_path": path, "content": string(input["content"])]))
        case "edit":
            let edits = input["edits"] as? [Object] ?? [input]
            upsert(Self.claudeCall("Edit", id: id, input: ["file_path": path, "old_string": edits.map { string($0["oldText"]) }.joined(separator: "\n⋯\n"), "new_string": edits.map { string($0["newText"]) }.joined(separator: "\n⋯\n")]))
        case let tool where tool.hasPrefix("ymux_"): upsert(Self.claudeCall("mcp__ymux__" + tool, id: id, input: input))
        default: upsert(Self.claudeCall(tool, id: id, input: input))
        }
    }
    func setPiResult(_ id: String, _ result: Object, done: Bool, failed: Bool) { setResult(id, Self.resultText(result["content"]), done: done, failed: failed) }
}
