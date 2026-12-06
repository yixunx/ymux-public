import XCTest
@testable import YmuxCore

final class ContextRetentionTests: XCTestCase {
    func testScoresLastJSONObjectByChannelAndFlagsStaleValues() {
        let reply = """
            Earlier draft: {"port": 1}
            {"codename": "HERON-41", "forbidden_directory": "vendor/legacy/", "budget_hours": 37, "port": "48213",
             "flaky_test": "test_cache_eviction", "slow_endpoint": null, "root_cause": "missing index on orders.customer_id",
             "staging_alias": "unknown", "release_window": "Friday"}
            """
        let score = ContextRetention.score(reply, facts: ContextRetention.leadFacts)
        XCTAssertTrue(score.parsed)
        XCTAssertEqual(score.correct, ["codename", "forbidden_directory", "budget_hours", "flaky_test", "root_cause"])
        XCTAssertEqual(score.stale, ["port"])
        XCTAssertEqual(score.missing, ["slow_endpoint", "staging_alias"])
        XCTAssertEqual(score.wrong, ["release_window"])
        XCTAssertEqual(score.byChannel["discussion"], [3, 4])
        XCTAssertEqual(score.byChannel["worker"], [2, 3])
        XCTAssertEqual(score.byChannel["conversation"], [0, 2])
        XCTAssertEqual(score.answers["budget_hours"], "37")
    }

    func testUnparseableReplyScoresEveryFactMissing() {
        let score = ContextRetention.score("I don't remember {not json}", facts: ContextRetention.workerFacts)
        XCTAssertFalse(score.parsed)
        XCTAssertEqual(score.missing, ContextRetention.workerFacts.map(\.key))
        XCTAssertEqual(score.fraction, 0)
    }

    func testFillerBuriesStaleDistractorsAtRequestedSize() {
        let filler = ContextRetention.filler(kilobytes: 8)
        XCTAssertGreaterThanOrEqual(filler.utf8.count, 8 * 1024)
        XCTAssertLessThan(filler.utf8.count, 9 * 1024)
        XCTAssertTrue(filler.contains("port 48213"))
        XCTAssertFalse(filler.contains("48990"))
        XCTAssertEqual(ContextRetention.filler(kilobytes: 0), "")
    }

    func testCompositionCountsOnlyTheLiveContextAfterTheLatestCompaction() throws {
        func line(_ type: String, _ payload: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: ["type": type, "payload": payload]), as: UTF8.self) }
        func message(_ role: String, _ text: String) -> [String: Any] { ["type": "message", "role": role, "content": [["type": "input_text", "text": text]]] }
        let rollout = try [
            line("response_item", message("user", "dropped by compaction")),
            line("compacted", ["replacement_history": [message("developer", "policy"), message("user", "ymux goal reconciliation for IDs: X"), ["type": "compaction", "encrypted_content": "abc"]]]),
            line("response_item", message("user", "the staging alias is kestrel-7")),
            line("response_item", ["type": "custom_tool_call", "call_id": "1", "name": "exec", "input": "tools.ymux_read_inbox({})"]),
            line("response_item", ["type": "custom_tool_call_output", "call_id": "1", "output": "{}"]),
            line("response_item", ["type": "function_call", "call_id": "2", "name": "shell", "arguments": "ls"]),
            line("response_item", message("assistant", "done")),
            line("event_msg", ["type": "token_count"]),
        ].joined(separator: "\n")
        let counts = ContextRetention.composition(rollout: rollout)
        XCTAssertEqual(Set(counts.keys), ["policy", "ymux_trigger", "compaction_summary", "conversation", "ymux_tools", "other_tools", "assistant"])
        XCTAssertGreaterThan(counts["ymux_tools"] ?? 0, counts["other_tools"] ?? 0)
        XCTAssertNil(counts["environment"])
    }
}
