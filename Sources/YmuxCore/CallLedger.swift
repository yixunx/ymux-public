import Foundation
import YmuxProtocol

/// One thread. Raw usage is consumed at call boundaries even when no panel follows the feed.
/// The ring stores numeric samples and tool identities. Large documents never enter a feed.
@MainActor final class CallLedger {
    let thread: String
    var meter: ContextMeter
    let channel: ContextMeterChannel
    var breakdown: [InspectionSection]?
    var pi = PiSystemPrompt()
    var documents: [InspectionSection] = []
    private var ring: [InspectionCall] = []
    private(set) var earlier = 0
    // Count evicted turns separately from calls so even a split turn keeps its numbering.
    private(set) var earlierTurns = 0
    private(set) var earlierInTurn = 0
    private var previous: InspectionCall?
    private var lastEnd: Date?
    private var lastEffort: String?
    private var lastDigest: String?
    private var tools: [(id: String, name: String)] = []
    var claudeToolNames: [String: String] = [:]
    private var interrupted = false
    private var start: Date?
    private var pricedCalls = 0
    private var receipt = TurnReceipt(turnID: UUID().uuidString)
    var turn: String { receipt.turnID }
    var resumed = false
    var pendingReviews: [String: FeedDecision] = [:]
    var calls: [InspectionCall] {
        guard earlier > 0 else { return ring }
        let i = earlier % Self.limit
        return Array(ring[i...] + ring[..<i])
    }
    static let limit = 200

    init(thread: String, basis: String, channel: ContextMeterChannel) {
        self.thread = thread
        self.channel = channel
        meter = ContextMeter(basis: basis)
        meter.threadID = thread
    }

    /// Import the bounded history ring without replacing a live turn, its receipt or its channel.
    func backfillClaude(_ history: CallLedger) {
        guard ring.isEmpty, thread == history.thread else { return }
        if documents.isEmpty { documents = history.documents }
        guard !history.ring.isEmpty else { return }
        ring = history.ring
        earlier = history.earlier
        earlierTurns = history.earlierTurns
        earlierInTurn = history.earlierInTurn
        previous = history.previous
        meter.used = history.meter.used
        meter.callID = history.meter.callID
        channel.update(meter)
    }

    func begin(_ id: String = UUID().uuidString, at date: Date = Date()) {
        if id == turn && start != nil { return }
        pricedCalls = 0
        receipt = TurnReceipt(turnID: id)
        start = date
        interrupt()
    }

    func interrupt() {
        tools.removeAll(keepingCapacity: true)
        interrupted = true
    }

    func breakContinuity() {
        previous = nil
        interrupt()
    }

    func resetSegment() {
        breakContinuity()
        claudeToolNames.removeAll(keepingCapacity: true)
        breakdown = nil
        meter.used = nil
        meter.callID = nil
        channel.update(meter)
    }

    func tool(_ id: String, _ name: String) {
        guard !interrupted, !id.isEmpty, tools.count < 400, !tools.contains(where: { $0.id == id }) else { return }
        tools.append((id, String(name.prefix(80))))
    }

    func injection(_ text: String) {
        guard let block = text.range(of: "<ymux-application-context>"),
              let end = text.range(of: "</ymux-application-context>", range: block.upperBound..<text.endIndex) else { return }
        let injection = String(text[block.lowerBound..<end.upperBound])
        guard documents.last?.document != injection || documents.last?.source != "ymux · \(turn.prefix(8))" else { return }
        document("Turn context", injection, source: "ymux · \(turn.prefix(8))")
    }

    func document(_ title: String, _ text: String, source: String, itemID: String? = nil) {
        guard !text.isEmpty else { return }
        let clipped = text.utf8.count > 256_000
        let body = clipped ? String(decoding: text.utf8.prefix(256_000), as: UTF8.self) : text
        documents.append(.init("instructions", "document", title, "observed", document: body,
                               source: source + (clipped ? " · truncated" : ""), itemID: itemID))
        while documents.count > 32 || documents.reduce(0, { $0 + ($1.document?.utf8.count ?? 0) }) > 1_000_000 {
            documents.removeFirst()
        }
    }

    @discardableResult
    func record(_ sample: InspectionCall, used: Int? = nil, at date: Date = Date(),
                effort: String? = nil, digest: String? = nil, claude: Bool = false) -> InspectionCall? {
        guard sample.prompt > 0, sample.output >= 0, !ring.contains(where: { $0.id == sample.id }) else { return nil }
        var call = sample
        if let prior = previous {
            if let read = call.cacheRead, read >= 0 {
                let missed = max(0, prior.prompt - read)
                if missed >= 10_000, Double(missed) >= 0.2 * Double(prior.prompt) {
                    var note: String?
                    if let model = call.model, let old = prior.model, old != model { note = "after model change" }
                    else if let effort, let lastEffort, lastEffort != effort { note = "after effort change" }
                    else if let digest, let lastDigest, digest != lastDigest { note = "after instruction change" }
                    else if resumed { note = "after resume" }
                    else if let lastEnd, date.timeIntervalSince(lastEnd) >= 1800 {
                        note = "after \(Int(date.timeIntervalSince(lastEnd) / 60))m idle"
                    }
                    call.drop = CacheDrop(turnID: call.turnID, uncached: missed, observation: note, creationTokens: claude ? call.cacheWrite : nil)
                }
            }
            if !interrupted, let last = tools.last, call.turnID == prior.turnID {
                call.tools = tools.map(\.name)
                call.toolIDs = tools.map(\.id)
                call.toolID = last.id
                call.delta = max(0, call.prompt - prior.prompt - prior.output)
            }
        }
        tools.removeAll(keepingCapacity: true)
        resumed = false
        interrupted = false
        previous = call
        lastEnd = date
        lastEffort = effort
        lastDigest = digest
        if ring.count < Self.limit { ring.append(call) }
        else {
            let head = earlier % Self.limit
            if ring[head].turnID == ring[(head + 1) % Self.limit].turnID {
                earlierInTurn += 1
            } else {
                earlierTurns += 1
                earlierInTurn = 0
            }
            ring[head] = call
            earlier += 1
        }
        if turn == call.turnID {
            receipt.calls += 1
            receipt.output += call.output
            if let drop = call.drop { receipt.uncached = (receipt.uncached ?? 0) + drop.uncached }
            if let cost = call.cost {
                pricedCalls += 1
                receipt.cost = (receipt.cost ?? 0) + cost
                receipt.costReported = (receipt.costReported ?? true) && call.costReported == true
            }
        }
        breakdown = nil
        meter.used = used ?? call.prompt
        meter.callID = call.id
        if let ceiling = call.ceiling, ceiling > 0 { meter.ceiling = ceiling }
        channel.update(meter)
        return call
    }

    func finish(durationMs: Int? = nil, at date: Date = Date()) -> AgentFeedItem? {
        guard let start else { return nil }
        self.start = nil
        guard receipt.calls > 0 else { return nil }
        let duration = durationMs ?? max(0, Int(date.timeIntervalSince(start) * 1000))
        if pricedCalls != receipt.calls { receipt.cost = nil; receipt.costReported = nil }
        receipt.durationMs = duration
        let tail = (earlier + ring.count - 1) % Self.limit
        ring[tail].turnDurationMs = duration
        guard receipt.calls > 1 || duration >= 10_000 else { return nil }
        let output = receipt.output < 1000 ? "\(receipt.output) out" : String(format: "%.1fk out", Double(receipt.output) / 1000)
        var parts = [InspectionCall.duration(duration), "\(receipt.calls) call" + (receipt.calls == 1 ? "" : "s"), output]
        if let missed = receipt.uncached { parts.append("~\(InspectionCall.tokens(missed)) uncached") }
        if let cost = receipt.cost { parts.append(String(format: "$%.3f", cost)) }
        var item = AgentFeedItem(id: "receipt:" + turn, kind: .status, text: parts.joined(separator: " · "), timestamp: date)
        item.receipt = receipt
        return item
    }

    static func annotate(_ call: InspectionCall, ceiling: Int?, items: inout [AgentFeedItem]) {
        if let id = call.toolID, let delta = call.delta, delta >= 8000, let ceiling, ceiling > 0,
           Double(delta) >= Double(ceiling) * 0.02, let i = items.lastIndex(where: { $0.id == id }),
           items[i].contextDelta == nil {
            items[i].contextDelta = delta
            items[i].contextDeltaTools = call.tools?.count
        }
        if let drop = call.drop {
            var item = AgentFeedItem(id: "cache:" + call.id, kind: .status, text: drop.label)
            item.cacheDrop = drop
            items.append(item)
            if items.count > SessionFeed.itemLimit { items.removeFirst() }
        }
    }
}

extension InspectionCall {
    init?(claude usage: Object, id: String, turn: String, stop: String?, ttft: Int?) {
        guard !id.isEmpty, let input = usage["input_tokens"] as? Int, let out = usage["output_tokens"] as? Int else { return nil }
        let read = usage["cache_read_input_tokens"] as? Int, write = usage["cache_creation_input_tokens"] as? Int
        self.init(id: id, turnID: turn, prompt: input + (read ?? 0) + (write ?? 0), output: out)
        cacheRead = read
        cacheWrite = write
        reasoning = object(usage["output_tokens_details"])["thinking_tokens"] as? Int
        self.stop = stop
        ttftMs = ttft
    }

    init?(codex usage: Object, turn: String) {
        let last = object(usage["last"])
        guard let input = last["inputTokens"] as? Int, let out = last["outputTokens"] as? Int else { return nil }
        let cumulative = object(usage["total"])["totalTokens"] as? Int
        self.init(id: cumulative.map { "\(turn):\($0)" } ?? UUID().uuidString, turnID: turn, prompt: input, output: out)
        cacheRead = last["cachedInputTokens"] as? Int
        cacheWrite = last["cacheWriteInputTokens"] as? Int
        reasoning = last["reasoningOutputTokens"] as? Int
        total = last["totalTokens"] as? Int
        ceiling = usage["modelContextWindow"] as? Int
    }

    init?(pi message: Object, turn: String, fallback: String) {
        let usage = object(message["usage"])
        guard string(message["role"]) == "assistant", let input = usage["input"] as? Int, let out = usage["output"] as? Int else { return nil }
        let read = usage["cacheRead"] as? Int, write = usage["cacheWrite"] as? Int
        let response = string(message["responseId"])
        self.init(id: response.isEmpty ? fallback : response, turnID: turn, prompt: input + (read ?? 0) + (write ?? 0), output: out)
        cacheRead = read
        cacheWrite = write
        reasoning = usage["reasoning"] as? Int
        total = usage["totalTokens"] as? Int
        let price = object(usage["cost"])
        cost = price["total"] as? Double
        costReported = price["totalFromProvider"] as? Bool == true
        stop = message["stopReason"] as? String
        model = message["model"] as? String
    }
}

/// ACP's turnUsage and the final response are cumulative for one prompt. A steer
/// can replace a running prompt without identifying which updates belong to it.
struct AgyUsageCounter {
    private var last: [String: Int] = [:]
    private(set) var valid = false
    mutating func begin(overlapping: Bool) { last = [:]; valid = !overlapping }
    mutating func invalidate() { valid = false }
    mutating func take(_ usage: Object, turn: String, size: Int?) -> InspectionCall? {
        guard valid, !usage.isEmpty else { return nil }
        var now: [String: Int] = [:], delta: [String: Int] = [:]
        for field in ["inputTokens", "cachedReadTokens", "cachedWriteTokens", "outputTokens", "thoughtTokens", "totalTokens"] {
            guard let n = usage[field] as? Int else { continue }
            guard n >= last[field, default: 0] else { valid = false; return nil }
            delta[field] = n - last[field, default: 0]
            now[field] = n
        }
        guard let input = delta["inputTokens"], let out = delta["outputTokens"], let read = delta["cachedReadTokens"] else { return nil }
        last = now
        guard input + read > 0 else { return nil }
        var call = InspectionCall(id: UUID().uuidString, turnID: turn, prompt: input + read, output: out)
        call.cacheRead = read
        call.cacheWrite = delta["cachedWriteTokens"]
        call.reasoning = delta["thoughtTokens"]
        call.total = delta["totalTokens"]
        call.ceiling = size
        return call
    }
}

@MainActor extension Coordinator {
    func ledger(_ id: String) -> CallLedger {
        let session = view.session(id)
        let thread = session?.threadID ?? ""
        if let current = callLedgers[id], current.thread == thread { return current }
        let basis: String
        switch session?.provider {
        case .agy: basis = "Antigravity window usage, including output"
        case .pi: basis = "Pi estimated projected context, including output"
        case .claude: basis = "Latest Claude prompt, including cache reads and writes"
        default: basis = "Latest Codex input, including cached input"
        }
        let ledger = CallLedger(thread: thread, basis: basis, channel: liveOutput.meterChannel(for: id))
        ledger.meter.used = session?.contextTokens
        if session?.provider == .pi { ledger.meter.estimated = true }
        callLedgers[id] = ledger
        return ledger
    }

    func recordCall(_ sample: InspectionCall, for id: String, used: Int? = nil, acp: AgyACPSession? = nil) {
        let log = ledger(id), session = view.session(id)
        var sample = sample
        sample.model = sample.model ?? session?.modelChoice?.model
        let digest = threadPolicies[log.thread] ?? session?.claudeHeldContext?.digest ?? acp?.appliedSystemPromptDigest
        guard let call = log.record(sample, used: used, effort: session?.modelChoice?.effort, digest: digest, claude: session?.provider == .claude) else { return }
        let ceiling = log.meter.ceiling
        guard call.drop != nil || (call.delta ?? 0) >= 8000 else { return }
        if let acp {
            CallLedger.annotate(call, ceiling: ceiling, items: &acp.feedItems)
            scheduleAgyFeedFlush(id, acp: acp)
        } else {
            feed(id) { CallLedger.annotate(call, ceiling: ceiling, items: &$0.items) }
        }
    }

    func finishCalls(_ id: String, durationMs: Int? = nil) {
        if let item = callLedgers[id]?.finish(durationMs: durationMs) { feed(id) { $0.upsert(item) } }
    }
}
