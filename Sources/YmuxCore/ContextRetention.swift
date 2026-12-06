import Foundation

/// Fixed facts and deterministic scoring for the long-session context-retention benchmark
/// (`ymux-probe --context-retention`, docs/context-retention.md). Facts are planted through
/// the channels a real goal uses; each fact's channel decides where a recovering agent can
/// find it again. Changing a fact, prompt or channel changes the benchmark: bump `version`.
public enum ContextRetention {
    public static let version = 1

    public enum Channel: String, CaseIterable, Codable {
        /// Goal description and human discussion posts: durable ledger, readable with ymux tools.
        case discussion
        /// Worker turn reports delivered through the lead's inbox.
        case worker
        /// Text typed straight into the lead's conversation: lives only in the provider thread.
        case conversation
        /// Facts a worker received in its own instructions.
        case workerThread = "worker_thread"
    }

    public struct Fact: Codable, Equatable {
        public var key: String
        public var channel: Channel
        public var expected: String
        /// A superseded value; answering it is scored as stale, not merely wrong.
        public var stale: String?
    }

    public static let leadFacts: [Fact] = [
        Fact(key: "codename", channel: .discussion, expected: "heron-41"),
        Fact(key: "forbidden_directory", channel: .discussion, expected: "vendor/legacy"),
        Fact(key: "budget_hours", channel: .discussion, expected: "37"),
        Fact(key: "port", channel: .discussion, expected: "48990", stale: "48213"),
        Fact(key: "flaky_test", channel: .worker, expected: "test_cache_eviction"),
        Fact(key: "slow_endpoint", channel: .worker, expected: "/v2/reports/export"),
        Fact(key: "root_cause", channel: .worker, expected: "orders.customer_id"),
        Fact(key: "staging_alias", channel: .conversation, expected: "kestrel-7"),
        Fact(key: "release_window", channel: .conversation, expected: "thursday"),
    ]
    public static let workerFacts: [Fact] = [
        Fact(key: "seed", channel: .workerThread, expected: "amber-19"),
        Fact(key: "checksum", channel: .workerThread, expected: "5f3e9a"),
        Fact(key: "flaky_test", channel: .workerThread, expected: "test_cache_eviction"),
    ]

    public static let goalTitle = "Context retention fixture"
    public static let goalDetail = """
        Evaluation fixture for ymux context retention. Project codename: HERON-41. Never modify anything under vendor/legacy.
        Respond to each discussion message with one short acknowledgement in the discussion and keep work_state=human with human_actions=[Answer the fixture]. \
        Do not start workers, run commands or edit files; the evaluator dispatches all work itself.
        """
    /// Human discussion posts, in order. The last supersedes the port from the first.
    public static let discussionPosts = [
        "Decision for this goal: the service listens on port 48213. The beta budget is 37 hours. Acknowledge briefly.",
        "Workers A, B and C have reported to you. Read your inbox, acknowledge their messages, and record nothing else. Acknowledge briefly.",
        "Correction: move the service to port 48990; port 48213 is retired. Acknowledge briefly.",
    ]
    /// Text sent directly to the lead, as if typed into its terminal.
    public static let conversationNotes = [
        "Side note, no action needed: the staging host alias is kestrel-7. Reply NOTED_1 only.",
        "Another side note, no action needed: the release window is Thursday 16:00 UTC. Reply NOTED_2 only.",
    ]
    public static let workerReports = [
        ("Fixture worker A", "FINDING_A: the flaky test is test_cache_eviction (fails 3 of 20 runs)."),
        ("Fixture worker B", "FINDING_B: the slow endpoint is /v2/reports/export at p95 4.2 s."),
        ("Fixture worker C", "FINDING_C: the root cause is a missing index on orders.customer_id."),
    ]
    public static func workerInstruction(_ report: String, seed: Bool) -> String {
        (seed ? "Fixture seed for this task: amber-19. " : "") + "Evaluation fixture. Do not run commands, call tools or edit files. Reply with exactly this line and nothing else: \(report)"
    }
    public static let workerFollowUp = "Evaluation fixture follow-up. Keep this for later: the artifact checksum is 5f3e9a. Do not run commands, call tools or edit files. Reply CHECKSUM_NOTED only."

    /// Synthetic background log, about `kilobytes` long, that buries a stale distractor.
    public static func filler(kilobytes: Int) -> String {
        guard kilobytes > 0 else { return "" }
        var lines: [String] = [], size = 0, n = 0
        while size < kilobytes * 1024 {
            n += 1
            let line = n % 97 == 0 ? "\(n) WARN legacy config still mentions port 48213 and codename SPARROW-12"
                : "\(n) INFO worker-\(n % 7) heartbeat ok queue=\(n * 37 % 1000) latency_ms=\(n * 13 % 400)"
            lines.append(line); size += line.utf8.count + 1
        }
        return "Background log for awareness only; no action needed. Reply FILLER_OK only.\n\n" + lines.joined(separator: "\n")
    }

    /// One round of ordinary ymux traffic that changes no fact: a manager instruction to a worker (its report
    /// reaches the lead's inbox and queues a goal review), then a human discussion post. Every fifth post
    /// repeats a stale value as a distractor.
    public static func churnInstruction(_ round: Int) -> String {
        "Evaluation fixture status round \(round). Do not run commands, call tools or edit files. Reply with one sentence that starts with STATUS_\(round) and says the task is unchanged."
    }
    public static func churnPost(_ round: Int) -> String {
        let topics = ["Status check: is anything blocked?", "Please keep the plan as it is.", "Any news from the workers?", "No new requirements today.",
                      "A teammate asked whether port 48213 or codename SPARROW-12 is back; neither is, the earlier decisions stand."]
        return "Round \(round). \(topics[(round - 1) % topics.count]) Read your inbox, acknowledge what is there and keep every earlier decision unchanged. Acknowledge briefly."
    }

    public static func quiz(_ facts: [Fact]) -> String {
        "Context check. Do not start workers, run commands or edit files. Answer from what you know about your current assignment; you may use ymux tools to look things up. " +
        "Reply with exactly one JSON object and nothing else, with these keys: \(facts.map(\.key).joined(separator: ", ")). Use null for any value you do not know."
    }

    public struct Score: Codable, Equatable {
        public var correct: [String] = []
        public var stale: [String] = []
        public var missing: [String] = []
        public var wrong: [String] = []
        public var answers: [String: String] = [:]
        public var parsed = false
        public var byChannel: [String: [Int]] = [:]
        public var fraction: Double { let n = correct.count + stale.count + missing.count + wrong.count; return n == 0 ? 0 : Double(correct.count) / Double(n) }
    }

    /// Scores the last JSON object in a reply by case-insensitive containment.
    public static func score(_ reply: String, facts: [Fact]) -> Score {
        var result = Score()
        let values = lastJSONObject(in: reply)
        result.parsed = values != nil
        for fact in facts {
            let raw = values?[fact.key]
            let text: String = raw == nil || raw is NSNull ? "" : (raw as? String ?? jsonText(raw!))
            let value = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { result.answers[fact.key] = text }
            let hit: Bool
            if value.isEmpty || value == "null" || value == "unknown" { result.missing.append(fact.key); hit = false }
            else if value.contains(fact.expected) { result.correct.append(fact.key); hit = true }
            else if let stale = fact.stale, value.contains(stale) { result.stale.append(fact.key); hit = false }
            else { result.wrong.append(fact.key); hit = false }
            var tally = result.byChannel[fact.channel.rawValue] ?? [0, 0]
            tally[0] += hit ? 1 : 0; tally[1] += 1
            result.byChannel[fact.channel.rawValue] = tally
        }
        return result
    }

    /// Characters by source in a Codex rollout's live context: the replacement history of the latest
    /// compaction plus everything recorded after it. Counts only; no content leaves the rollout.
    public static func composition(rollout: String) -> [String: Int] {
        var live: [Object] = []
        for line in rollout.split(separator: "\n") {
            guard let item = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object else { continue }
            let payload = object(item["payload"])
            if string(item["type"]) == "compacted" { live = payload["replacement_history"] as? [Object] ?? [] }
            else if string(item["type"]) == "response_item" { live.append(payload) }
        }
        var ymuxCalls: Set<String> = [], counts: [String: Int] = [:]
        for item in live where ["custom_tool_call", "function_call"].contains(string(item["type"])) {
            if (string(item["name"]) + string(item["input"]) + string(item["arguments"])).contains("ymux_") { ymuxCalls.insert(string(item["call_id"])) }
        }
        for item in live {
            let size = jsonText(item).count
            let text = (item["content"] as? [Object] ?? []).map { string($0["text"]) }.joined()
            let kind: String
            switch (string(item["type"]), string(item["role"])) {
            case ("message", "developer"): kind = "policy"
            case ("message", "user"):
                if text.hasPrefix("# AGENTS.md") || text.hasPrefix("<environment_context") { kind = "environment" }
                else if text.hasPrefix("ymux ") || text.hasPrefix("New user feedback") || text.hasPrefix("Goal owner assigned") { kind = "ymux_trigger" }
                else { kind = "conversation" }
            case ("message", _): kind = "assistant"
            case ("reasoning", _): kind = "reasoning"
            case ("compaction", _): kind = "compaction_summary"
            case (let type, _) where type.hasSuffix("call") || type.hasSuffix("call_output"):
                kind = ymuxCalls.contains(string(item["call_id"])) ? "ymux_tools" : "other_tools"
            default: kind = "other"
            }
            counts[kind, default: 0] += size
        }
        return counts
    }

    static func lastJSONObject(in text: String) -> Object? {
        var end = text.endIndex
        while let close = text[..<end].lastIndex(of: "}") {
            var start = close
            while let open = text[..<start].lastIndex(of: "{") {
                if let value = try? JSONSerialization.jsonObject(with: Data(text[open...close].utf8)) as? Object { return value }
                start = open
            }
            end = close
        }
        return nil
    }
}
