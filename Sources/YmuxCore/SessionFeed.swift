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
    /// Empty reasoning blocks can stay invisible until item/completed.
    var codexStarts: [String: (date: Date, wireMs: Double?)] = [:]
    var outputs = AgyBoundedToolOutputStore()
    var compactionInput: (itemID: String, tokens: Int)?
    /// Calls that haven't returned: item ID → what the panel says meanwhile.
    var running: [(id: String, label: String)] = []
    /// Live events that arrived while history was being read; they come after it.
    var held: [() -> Void]? = nil
    var flushTask: Task<Void, Never>?
    /// Claude Code: blocks seen of each API message, which arrives one block at a time.
    private var blocks: [String: Int] = [:]
    private var blockOrder: [String] = []

    init(sessionID: String, threadID: String) { self.sessionID = sessionID; self.threadID = threadID }

    static let itemLimit = 400

    func upsert(_ item: AgentFeedItem, replaceStart: Bool = false) {
        if let at = items.lastIndex(where: { $0.id == item.id }) {
            var next = item
            if !item.hasKnownTimestamp || (items[at].hasKnownTimestamp && !replaceStart) {
                next.timestamp = items[at].timestamp
                next.timestampKnown = items[at].timestampKnown
            }
            next.completedAt = item.completedAt ?? items[at].completedAt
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
            if items.count > Self.itemLimit {
                let evicted = items.removeFirst()
                running.removeAll { $0.id == evicted.id }
            }
        }
        if item.kind == .tool || item.kind == .background {
            running.removeAll { $0.id == item.id }
            if item.toolStatus == .inProgress || item.toolStatus == .pending { running.append((item.id, Self.label(item))) }
        }
    }
    /// History can lag an input already delivered to the provider. Insert it before that turn's
    /// first result, then replay held events normally (upsert uses the same provider ID).
    func reconcile(_ users: [AgentFeedItem]) {
        var start = items.startIndex
        for user in users {
            if let at = items.firstIndex(where: { $0.id == user.id }) {
                start = max(start, at + 1)
                continue
            }
            // Provider timestamps have millisecond precision, while the local clock can be finer.
            // If history begins with an untimestamped assistant/tool row and no leading user prompt,
            // place the first handed prompt ahead of it rather than appending after the reply.
            let index = items[start...].firstIndex { $0.hasKnownTimestamp && $0.timestamp.timeIntervalSince(user.timestamp) > -0.001 }
                ?? (start == items.startIndex && items.first.map { !$0.hasKnownTimestamp && $0.kind != .user } == true ? start : items.endIndex)
            items.insert(user, at: index)
            start = index + 1
        }
    }
    /// Adds streamed text to its block, which starts with it.
    func stream(_ text: String, id: String, kind: AgentFeedItem.Kind) {
        guard !text.isEmpty else { return }
        if let at = items.lastIndex(where: { $0.id == id }) { items[at].text += text }
        else { upsert(AgentFeedItem(id: id, kind: kind, text: text, title: kind == .thought ? "Thinking" : nil, timestamp: codexStarts[id]?.date ?? Date(), timestampKnown: true)) }
        activeStatus = kind == .thought ? "Thinking…" : "Responding…"
    }
    func settle() {
        for at in items.indices where items[at].toolStatus == .inProgress || items[at].toolStatus == .pending { items[at].toolStatus = .cancelled }
        codexStarts.removeAll()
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
    func setOutput(_ text: String, on item: inout AgentFeedItem, older: Bool = false) {
        item.outputBytes = text.utf8.count
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let count = text.count
        guard count > Coordinator.agyToolOutputLimit else { item.output = text; return }
        item.output = String(text.prefix(Coordinator.agyToolOutputLimit))
        item.outputTruncated = true; item.outputTotalChars = count
        outputs.store(text, for: item.id, older: older)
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
        if feed.held != nil { feed.held?.append { [weak feed] in if let feed { change(feed) } }; return }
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
    public var supportsFeedReload: Bool { true }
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

    /// Both list entries and notifications can wrap timing fields around the item.
    static func codexFeedEntry(_ entry: Object) -> Object {
        var item = object(entry["item"])
        for field in ["startedAtMs", "completedAtMs"] {
            if let ms = entry[field] as? NSNumber { item[field] = ms }
        }
        return item
    }

    func loadCodexFeed(_ session: Session, _ feed: SessionFeed) async {
        var items: [AgentFeedItem] = [], cursor: String?
        let recent = codexTurnUsers[session.id]
        var firstInTurn: String?
        repeat {
            var params: Object = ["threadId": session.threadID, "limit": Self.itemPageSize, "sortDirection": "desc"]
            if let cursor { params["cursor"] = cursor }
            guard let page = try? await client.call("thread/items/list", params, timeout: 60) else { break }
            guard sessionFeeds[session.id] === feed else { return }
            for entry in page["data"] as? [Object] ?? [] {
                let shown = codexFeedItems(Self.codexFeedEntry(entry), feed: feed)
                if let first = shown.first, recent?.turn == entry["turnId"] as? String { firstInTurn = first.id }
                items.append(contentsOf: shown.reversed())
            }
            let next = page["nextCursor"] as? String
            cursor = next == cursor || next == "" ? nil : next
        } while cursor != nil && items.count < SessionFeed.itemLimit
        feed.items = items.reversed()
        if let recent, recent.thread == session.threadID {
            // An initial input without a server timestamp still precedes the first item of its turn.
            if let user = recent.items.first, let firstInTurn, !feed.items.contains(where: { $0.id == user.id }),
               let at = feed.items.firstIndex(where: { $0.id == firstInTurn }) {
                feed.items.insert(user, at: at)
            }
            feed.reconcile(recent.items)
        }
        finishFeedHistory(feed, items: feed.items)
    }
    func noteCodexFeed(_ id: String, _ method: String, _ p: Object) {
        switch method {
        case "turn/started":
            codexTurnUsers[id] = nil
            ledger(id).begin(string(object(p["turn"])["id"]))
        case "turn/completed":
            finishCalls(id, durationMs: object(p["turn"])["durationMs"] as? Int)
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
        if method == "item/started" || method == "item/completed" {
            let raw = object(p["item"])
            if string(raw["type"]) == "userMessage", let session = view.session(id), session.headless == true,
               let user = SessionFeed.codexUser(raw) {
                let turn = p["turnId"] as? String ?? ledger(id).turn
                var recent = codexTurnUsers[id] ?? (thread: session.threadID, turn: turn, items: [])
                if recent.thread != session.threadID || recent.turn != turn { recent = (session.threadID, turn, []) }
                if !recent.items.contains(where: { $0.id == user.id }) {
                    recent.items.append(user)
                    if recent.items.count > 16 { recent.items.removeFirst() }
                    codexTurnUsers[id] = recent
                }
            }
        }
        guard sessionFeeds[id] != nil else { return }
        switch method {
        case "item/started", "item/completed":
            let entry = Self.codexFeedEntry(p), received = Date()
            if string(entry["type"]) == "contextCompaction", let before = ledger(id).meter.used {
                sessionFeeds[id]?.compactionInput = (string(entry["id"]), before)
            }
            feed(id) { [weak self] feed in
                guard let self else { return }
                var item = entry
                let key = string(item["id"])
                if method == "item/started" {
                    let ms = (item["startedAtMs"] as? NSNumber)?.doubleValue
                    feed.codexStarts[key] = (ms.map { Date(timeIntervalSince1970: $0 / 1000) } ?? received, ms)
                } else if let ms = feed.codexStarts[key]?.wireMs {
                    item["startedAtMs"] = ms
                }
                for shown in self.codexFeedItems(item, feed: feed) {
                    feed.upsert(shown, replaceStart: item["startedAtMs"] is NSNumber)
                }
                if method == "item/completed" { feed.codexStarts[key] = nil }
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
        let id = string(item["id"]), started = (item["startedAtMs"] as? NSNumber)?.doubleValue
        let start = started.map { Date(timeIntervalSince1970: $0 / 1000) } ?? feed.codexStarts[id]?.date
        var shown = AgentFeedItem(id: id, kind: .tool, timestamp: start ?? Date(),
                                  timestampKnown: start != nil || feed.held == nil)
        shown.durationMs = item["durationMs"] as? Int
        if let end = (item["completedAtMs"] as? NSNumber)?.doubleValue, end >= (started ?? 0) {
            shown.completedAt = Date(timeIntervalSince1970: end / 1000)
            if shown.durationMs == nil, let started { shown.durationMs = Int(exactly: end - started) }
        }
        shown.exitCode = item["exitCode"] as? Int
        shown.decision = callLedgers[feed.sessionID]?.pendingReviews[id]
        if let args = item["arguments"] as? Object { shown.measure(args) }
        shown.toolStatus = ["inProgress": .inProgress, "failed": .failed, "declined": .cancelled][string(item["status"])] ?? .completed
        switch string(item["type"]) {
        case "userMessage":
            guard var user = SessionFeed.codexUser(item) else { return [] }
            user.timestampKnown = shown.timestampKnown
            return [user]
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
            if let output = item["aggregatedOutput"] as? String { feed.setOutput(output, on: &shown, older: feed.held != nil) }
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
                feed.setOutput(content.map { string($0["text"]) }.filter { !$0.isEmpty }.joined(separator: "\n") + string(object(item["error"])["message"]), on: &shown, older: feed.held != nil)
            }
            return [shown]
        case "dynamicToolCall":
            shown.text = "call_mcp_tool"; shown.title = string(item["tool"]); shown.subtitle = string(item["tool"]).hasPrefix("ymux_") ? "ymux" : string(item["namespace"])
            shown.arguments = Self.formatToolArguments(object(item["arguments"]), toolName: shown.text)
            if item["success"] as? Bool == false { shown.toolStatus = .failed }
            if let content = item["contentItems"] as? [Object] { feed.setOutput(content.map { string($0["text"]) }.joined(separator: "\n"), on: &shown, older: feed.held != nil) }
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
        let log = ledger(session.id)
        // Do not mix history into a turn that starts while we read. Publish a backfill only
        // if the live ledger still needs it when the snapshot is complete.
        let history = log.calls.isEmpty ? CallLedger(thread: thread, basis: log.meter.basis, channel: ContextMeterChannel()) : nil
        await Task.detached { [weak self] in
            guard let url = Self.claudeTranscriptURL(threadID: thread, workspace: workspace, projects: projects),
                  var rows = try? TranscriptRows(url, claude: true) else { return }
            while let row = try? rows.next() {
                let boxed = UncheckedObject(row)
                let current = await MainActor.run { [weak self] in
                    guard self?.sessionFeeds[feed.sessionID] === feed else { return false }
                    feed.addClaudeRow(boxed.value)
                    history?.claudeHistory(boxed.value)
                    return true
                }
                if !current { break }
            }
        }.value
        guard sessionFeeds[session.id] === feed else { return }
        if let history { log.backfillClaude(history) }
        let agent = (terminals as? AgentRuns)?.headless[session.id] as? HeadlessClaude
        feed.reconcile(agent?.handedUsers(for: thread) ?? [])
        // A call the last process never finished isn't running now.
        if view.session(session.id)?.activeTurn == nil { feed.settle() }
        finishFeedHistory(feed, items: feed.items)
    }

    // MARK: Pi

    /// Pi gives its history over the protocol, so it needs its process.
    func loadPiFeed(_ session: Session, _ feed: SessionFeed) async {
        try? await ensureTerminalCLI(session.id)
        guard sessionFeeds[session.id] === feed else { return }
        guard let agent = (terminals as? AgentRuns)?.headless[session.id] as? HeadlessPi else { finishFeedHistory(feed, items: nil); return }
        agent.askForHistory()
    }
}

extension SessionFeed {
    static func codexUser(_ raw: Object) -> AgentFeedItem? {
        let text = userText(Coordinator.userText(raw))
        guard !text.isEmpty else { return nil }
        let sent = (raw["startedAtMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        return AgentFeedItem(id: string(raw["id"]), kind: .user, text: text, timestamp: sent ?? Date(), timestampKnown: true)
    }

    /// The ID of the main conversation's last message, including a user tool result.
    nonisolated static func lastClaudeRow(_ url: URL) -> String {
        guard var rows = try? TranscriptRows(url, claude: true) else { return "" }
        var last = ""
        while let row = try? rows.next() {
            if ["user", "assistant"].contains(string(row["type"])), row["isSidechain"] as? Bool != true {
                last = string(row["uuid"])
            }
        }
        return last
    }
    nonisolated static func resultText(_ content: Any?) -> String {
        content as? String ?? (content as? [Object] ?? []).map { string($0["type"]) == "image" ? "[image]" : string($0["text"]) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
    private static func date(_ row: Object) -> Date? {
        guard let raw = row["timestamp"] as? String else { return nil }
        return (try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(raw, strategy: .iso8601))
    }
    func beginTurn() {
        if Coordinator.agyStepsAreAllTerminal(steps) { steps = [] }
        activeStatus = "Thinking…"
    }

    /// One message, as Claude Code's stream and its history file both have it. The same message gets the same
    /// ID from either, so history read while a turn runs doesn't show twice.
    func addClaudeRow(_ row: Object) {
        guard row["isSidechain"] as? Bool != true, string(row["parent_tool_use_id"]).isEmpty else { return }
        let message = object(row["message"]), key = string(row["uuid"])
        let date = Self.date(row) ?? (held == nil && row["timestamp"] == nil ? Date() : nil)
        func add(_ item: AgentFeedItem) {
            var item = item
            if let date { item.timestamp = date }
            item.timestampKnown = date != nil
            upsert(item)
        }
        switch string(row["type"]) {
        case "assistant":
            let id = string(message["id"])
            for block in message["content"] as? [Object] ?? [] {
                let at = blocks[id, default: 0]
                if at == 0 {
                    blockOrder.append(id)
                    if blockOrder.count > Self.itemLimit { blocks[blockOrder.removeFirst()] = nil }
                }
                blocks[id] = at + 1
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
                    if let date, items[i].hasKnownTimestamp, date >= items[i].timestamp {
                        items[i].completedAt = date
                        items[i].durationMs = Int(date.timeIntervalSince(items[i].timestamp) * 1000)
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
        let sent = (message["timestamp"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        func add(_ item: AgentFeedItem) { var item = item; if let sent { item.timestamp = sent }; item.timestampKnown = sent != nil || held == nil; upsert(item) }
        let parts = message["content"] as? [Object] ?? [["type": "text", "text": string(message["content"])]]
        switch string(message["role"]) {
        case "user":
            let text = Self.userText(Self.resultText(parts))
            // Pi stores the input before emitting message_end. Either the event or get_messages
            // can arrive first, and Pi doesn't supply a stable message ID.
            if let sent, items.contains(where: { $0.kind == .user && $0.timestamp == sent && $0.text == text }) { return }
            if !text.isEmpty { add(AgentFeedItem(id: id, kind: .user, text: text)) }
        case "assistant":
            for (at, part) in parts.enumerated() {
                switch string(part["type"]) {
                case "text" where !string(part["text"]).isEmpty: add(AgentFeedItem(id: "\(id)#\(at)", kind: .assistant, text: string(part["text"])))
                case "thinking" where !string(part["thinking"]).isEmpty: add(AgentFeedItem(id: "\(id)#\(at)", kind: .thought, text: string(part["thinking"]), title: "Thinking"))
                case "toolCall": addPiCall(string(part["name"]), id: string(part["id"]), input: object(part["arguments"]))
                default: break
                }
            }
            if let error = message["errorMessage"] as? String, string(message["stopReason"]) == "error" { add(AgentFeedItem(id: id + "#error", kind: .status, text: error, title: "Error")) }
        case "toolResult":
            let tool = string(message["toolCallId"])
            setPiResult(tool, message, done: true, failed: message["isError"] as? Bool == true)
            if let sent, let i = items.lastIndex(where: { $0.id == tool }) {
                items[i].completedAt = sent
            }
        default: break
        }
    }
    func startPiCall(_ tool: String, id: String, input: Object, at date: Date) {
        addPiCall(tool, id: id, input: input)
        if let i = items.lastIndex(where: { $0.id == id }) {
            items[i].timestamp = date
            items[i].timestampKnown = true
        }
    }

    func addPiCall(_ tool: String, id: String, input: Object) {
        guard !items.contains(where: { $0.id == id }) else { return }
        // The enclosing message can precede execution by minutes. History has only the result time.
        func upsert(_ item: AgentFeedItem) {
            var item = item
            item.measure(input)
            item.timestampKnown = false
            self.upsert(item)
        }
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
