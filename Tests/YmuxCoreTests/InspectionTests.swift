import Foundation
import XCTest
import YmuxProtocol
@testable import YmuxCore

@MainActor final class InspectionTests: XCTestCase {
    private func ledger() -> CallLedger {
        CallLedger(thread: "thread", basis: "input", channel: ContextMeterChannel())
    }

    func testCallBoundariesAndColdStarts() async throws {
        let live = LiveOutput(), log = CallLedger(thread: "t", basis: "input", channel: live.meterChannel(for: "id"))
        live.setFeed([.init(kind: .assistant, text: "A")], for: "id")
        let revision = live.feedState(for: "id").revision
        log.begin("turn")
        var call = InspectionCall(id: "a", turnID: log.turn, prompt: 100_000, output: 500)
        call.model = "Model A"
        call.cacheRead = 0
        XCTAssertNil(log.record(call)?.drop)
        XCTAssertNil(log.record(call))
        log.tool("read", "Read")
        log.tool("bash", "Bash")
        call.id = "b"
        call.cacheRead = 10_200
        call.cacheWrite = 87000
        call.prompt = 132_300
        call.model = "Model B"
        let accepted = try XCTUnwrap(log.record(call, claude: true))
        XCTAssertEqual(accepted.delta, 31800)
        XCTAssertEqual(accepted.toolIDs, ["read", "bash"])
        XCTAssertEqual(accepted.toolID, "bash")
        XCTAssertNil(accepted.toolEntries)
        XCTAssertEqual(accepted.drop?.label, "Cache drop · ~89.8k uncached (after model change)")
        XCTAssertEqual(accepted.drop?.explanation, "Estimated from the adjacent call’s cache_read shortfall against the previous prompt. Explicit cache write (cache_creation_input_tokens): 87000.")
        XCTAssertEqual(live.feedState(for: "id").revision, revision)
        XCTAssertEqual(live.meterChannel(for: "id").value?.used, 132_300)
        var tools = [AgentFeedItem(id: "read", kind: .tool), AgentFeedItem(id: "bash", kind: .tool)]
        CallLedger.annotate(accepted, ceiling: 400_000, items: &tools)
        XCTAssertNil(tools[0].contextDelta)
        XCTAssertEqual(tools[1].contextDeltaTools, 2)
        XCTAssertEqual(tools.last?.kind, .status)
        log.interrupt()
        log.tool("3", "Read")
        call.id = "c"
        call.cacheRead = 121_000
        call.prompt = 200_000
        let quiet = try XCTUnwrap(log.record(call))
        XCTAssertNil(quiet.delta)
        XCTAssertNil(quiet.drop)
        XCTAssertEqual(log.finish(durationMs: 188000)?.text, "3m 08s · 3 calls · 1.5k out · ~89.8k uncached")
        XCTAssertNil(log.finish())
        log.begin()
        log.resetSegment()
        call.id = "d"
        call.turnID = log.turn
        call.cacheRead = 0
        XCTAssertNil(log.record(call)?.drop)
        XCTAssertNil(log.finish(durationMs: 9999))
    }

    func testDropRequiresBothThresholdsAndBreaksAfterMissingData() async {
        let log = ledger()
        log.begin()
        func record(_ prompt: Int, read: Int) -> CacheDrop? {
            var call = InspectionCall(id: UUID().uuidString, turnID: log.turn, prompt: prompt, output: 12)
            call.cacheRead = read
            return log.record(call)?.drop
        }
        XCTAssertNil(record(40000, read: 0))
        XCTAssertNil(record(100000, read: 31000))
        XCTAssertNil(record(50000, read: 85000))
        XCTAssertEqual(record(80000, read: 40000)?.uncached, 10000)
        log.breakContinuity()
        XCTAssertNil(record(90000, read: 0))
    }

    func testRingAndReceiptRetainDifferentHorizons() async {
        let log = ledger()
        log.begin()
        for n in 0..<415 { log.record(.init(id: String(n), turnID: log.turn, prompt: 12000, output: 1)) }
        XCTAssertEqual(log.calls.count, 200)
        XCTAssertEqual(log.calls.first?.id, "215")
        XCTAssertEqual(log.calls.last?.id, "414")
        XCTAssertEqual(log.earlier, 215)
        XCTAssertEqual(log.finish()?.receipt?.calls, 415)
    }

    func testNumberingSurvivesEvictedTurnsAndPartialFirstTurn() async {
        let log = ledger()
        for n in 0..<207 {
            log.record(.init(id: String(n), turnID: String(n / 5), prompt: 1000, output: 5))
        }
        let calls = log.inspectionCalls(feed: [], additionsOnly: false)
        XCTAssertEqual(log.earlier, 7)
        XCTAssertEqual(calls.prefix(4).compactMap(\.turnNumber), [2, 2, 2, 3])
        XCTAssertEqual(calls.prefix(4).compactMap(\.callInTurn), [3, 4, 5, 1])
        XCTAssertEqual(calls.last?.turnNumber, 42)
        XCTAssertEqual(calls.last?.callInTurn, 2)
    }

    func testLegacyCallAndNewEntriesRoundTrip() async throws {
        let wire = #"{"id":"a","turnID":"t","prompt":50,"output":20,"tools":["Read"],"toolID":"x","delta":30}"#
        var call = try JSONDecoder().decode(InspectionCall.self, from: Data(wire.utf8))
        XCTAssertNil(call.toolEntries)
        XCTAssertNil(call.toolIDs)
        XCTAssertNil(call.callInTurn)
        XCTAssertNil(call.turnNumber)
        call.toolIDs = ["x"]
        call.toolEntries = [.init(id: "x", name: "Read", outputBytes: 10, canJump: true)]
        call.turnNumber = 3
        call.callInTurn = 2
        let data = try JSONEncoder().encode(call)
        XCTAssertEqual(try JSONDecoder().decode(InspectionCall.self, from: data), call)
        struct OldCall: Decodable { var toolID: String; var tools: [String] }
        let old = try JSONDecoder().decode(OldCall.self, from: data)
        XCTAssertEqual(old.toolID, "x")
        XCTAssertEqual(old.tools, ["Read"])
    }

    func testClaudeTranscriptDedupAndContext() async throws {
        let log = ledger()
        let usage: Object = ["input_tokens": 200, "cache_read_input_tokens": 32000, "cache_creation_input_tokens": 100,
                             "output_tokens": 83, "output_tokens_details": ["thinking_tokens": 50]]
        let message: Object = ["id": "m", "usage": usage, "stop_reason": "tool_use",
                               "content": [["type": "tool_use", "id": "a", "name": "Read"],
                                           ["type": "tool_use", "id": "b", "name": "Bash"],
                                           ["type": "tool_use", "id": "c", "name": "mcp__ymux__ymux_read_goal"]] as [Object]]
        for _ in 0..<3 { log.claudeHistory(["type": "assistant", "message": message]) }
        XCTAssertEqual(log.calls.count, 1)
        XCTAssertEqual(log.calls.first?.prompt, 32300)
        XCTAssertEqual(log.calls.first?.reasoning, 50)
        XCTAssertEqual(log.calls.first?.output, 83)
        log.claudeContext(["rawMaxTokens": 400000, "maxTokens": 1000000, "autoCompactThreshold": 367000,
                           "categories": [["name": "Messages", "tokens": 14000], ["name": "MCP tools (deferred)", "tokens": 30000]] as [Object]])
        XCTAssertEqual(log.meter.ceiling, 400000)
        XCTAssertEqual(log.breakdown?.first?.facts?.count, 1)
        XCTAssertEqual(log.breakdown?.last?.facts?.first?.value, 30000)
        let results = ["a", "b", "c", "a"].map { ["type": "tool_result", "tool_use_id": $0] }
        log.claudeHistory(["type": "user", "message": ["content": results]])
        log.record(.init(id: "next", turnID: log.turn, prompt: 32500, output: 3))
        let feed = [AgentFeedItem(id: "a", kind: .tool, text: "read_file", title: "Read SKILL.md")]
        let batch = try XCTUnwrap(log.inspectionCalls(feed: feed, additionsOnly: true).first)
        XCTAssertEqual(batch.toolIDs, ["a", "b", "c"])
        XCTAssertEqual(batch.tools, ["read_file", "run_command", "call_mcp_tool"])
        XCTAssertEqual(batch.toolEntries?.map(\.name), ["read_file", "run_command", "call_mcp_tool"])
        XCTAssertEqual(batch.toolEntries?.first?.canJump, true)
        XCTAssertEqual(batch.toolEntries?.last?.canJump, false)
        XCTAssertNil(log.breakdown)
    }

    func testCodexRolloutKeepsEarlyUsageAndHonorsRollback() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let call = #"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":20,"output_tokens":5},"total_token_usage":{"total_tokens":25}}}}"#
        let padding = #"{"type":"response_item","payload":{"type":"function_call_output","output":"\#(String(repeating: "x", count: 6_100_000))"}}"#
        let rows = [#"{"type":"turn_context","payload":{"turn_id":"t"}}"#, call, padding]
        try rows.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(CallLedger.codexHistory(url).map(\.id), ["t:25"])
        for reset in [#"{"type":"compacted"}"#, #"{"type":"event_msg","payload":{"type":"thread_rolled_back"}}"#] {
            try [call, reset].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            XCTAssertTrue(CallLedger.codexHistory(url).isEmpty)
        }
    }

    func testCodexAndPiUsage() async throws {
        let codex = try XCTUnwrap(InspectionCall(codex: ["last": ["inputTokens": 81000, "cachedInputTokens": 80200, "outputTokens": 350,
                                                                      "reasoningOutputTokens": 100], "modelContextWindow": 270000], turn: "t"))
        XCTAssertEqual(codex.prompt, 81000)
        XCTAssertEqual(codex.reasoning, 100)
        XCTAssertEqual(codex.ceiling, 270000)
        let usage: Object = ["input": 200, "cacheRead": 32000, "cacheWrite": 100, "output": 400, "reasoning": 10,
                             "totalTokens": 32700, "cost": ["total": 0.018]]
        let pi = try XCTUnwrap(InspectionCall(pi: ["role": "assistant", "usage": usage], turn: "t", fallback: "p"))
        XCTAssertEqual(pi.prompt, 32300)
        XCTAssertEqual(pi.cost, 0.018)
        XCTAssertEqual(pi.costReported, false)
        var providerUsage = usage
        providerUsage["cost"] = ["total": 0.037, "totalFromProvider": true] as Object
        let priced = try XCTUnwrap(InspectionCall(pi: ["role": "assistant", "usage": providerUsage], turn: "t", fallback: "p2"))
        XCTAssertEqual(priced.costReported, true)
        XCTAssertEqual(pi.reasoning, 10)
        let log = ledger()
        log.piStats(["contextUsage": ["tokens": 120000, "contextWindow": 200000]])
        XCTAssertEqual(log.meter.ceiling, 200000)
        XCTAssertEqual(log.meter.used, 120000)
    }

    func testAgyCumulativeReconciliationAndOverlap() async {
        var counter = AgyUsageCounter()
        counter.begin(overlapping: false)
        let values = [[14961, 0, 137], [17398, 12741, 209], [19553, 25870, 278], [19553, 25870, 278]]
        let calls = values.compactMap { v in
            counter.take(["inputTokens": v[0], "cachedReadTokens": v[1], "outputTokens": v[2]], turn: "t", size: 1000000)
        }
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.map { $0.prompt + $0.output }, [15098, 15250, 15353])
        XCTAssertEqual(calls.reduce(0) { $0 + $1.prompt + $1.output }, 45701)
        let usage: Object = ["inputTokens": 50, "cachedReadTokens": 100, "outputTokens": 3]
        XCTAssertNil(counter.take(usage, turn: "t", size: nil))
        XCTAssertFalse(counter.valid)
        counter.begin(overlapping: true)
        XCTAssertNil(counter.take(usage, turn: "u", size: nil))
        counter.begin(overlapping: false)
        XCTAssertEqual(counter.take(usage, turn: "v", size: nil)?.prompt, 150)
    }

    func testPiSystemPatchesAndCompactionOutcomes() async throws {
        var prompt = PiSystemPrompt()
        prompt.apply(["content": "base", "sections": ["model": "old", "remove": "bad"], "toolsAdded": [["name": "read"]]])
        prompt.apply(["content": "extra", "sections": ["model": "new", "remove": NSNull()] as Object,
                      "toolsRemoved": [["name": "read"]], "toolsAdded": [["name": "edit"]]])
        XCTAssertEqual(prompt.prompt, "base\n\nextra\n\nnew")
        XCTAssertEqual(Array(prompt.tools.keys), ["edit"])
        let aborted = HeadlessPi.compaction(["aborted": true], reason: "manual")
        let failed = HeadlessPi.compaction(["errorMessage": "timeout"], reason: nil)
        XCTAssertEqual(aborted.kind, .status)
        XCTAssertEqual(aborted.text, "Compaction aborted")
        XCTAssertEqual(failed.kind, .status)
        XCTAssertTrue(failed.text.contains("timeout"))
        let compacted = HeadlessPi.compaction(["result": ["summary": "PRIVATE", "tokensBefore": 90000, "estimatedTokensAfter": 8000] as Object], reason: "threshold")
        XCTAssertEqual(compacted.hasSummary, true)
        XCTAssertTrue(compacted.subtitle?.contains("threshold") == true)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(compacted), as: UTF8.self).contains("PRIVATE"))
    }

    func testBackwardCompatibleFeedAndFutureSection() async throws {
        let old = AgentFeedItem(kind: .status, text: "legacy")
        let data = try JSONEncoder().encode(old)
        XCTAssertNil(try JSONDecoder().decode(AgentFeedItem.self, from: data).receipt)
        XCTAssertNil(object(try JSONSerialization.jsonObject(with: data))["durationMs"])
        struct OldFeed: Decodable {
            enum Kind: String, Decodable { case user, thought, assistant, tool, background, compaction, status }
            var kind: Kind
        }
        var item = old
        item.receipt = .init(turnID: "t")
        XCTAssertEqual(try JSONDecoder().decode(OldFeed.self, from: JSONEncoder().encode(item)).kind, .status)
        let wire = #"{"sections":[{"tab":"calls","shape":"future","title":"New","precision":"observed","extra":[1]}]}"#
        let answer = try JSONDecoder().decode(SessionInspection.self, from: Data(wire.utf8))
        XCTAssertEqual(answer.sections.first?.shape, "future")
    }
}
