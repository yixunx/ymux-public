import Foundation
import XCTest
import YmuxProtocol
@testable import YmuxCore

final class AgyTranscriptTimesTests: XCTestCase {
    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("session/.system_generated/logs"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testStepsParallelCallsDuplicatesAndLargeTranscript() throws {
        let dir = try directory()
        let url = dir.appendingPathComponent("session/.system_generated/logs/transcript_full.jsonl")
        try """
        invalid
        {"step_index":0,"type":"USER_INPUT","created_at":"2026-01-01T00:00:00Z","content":"<user>check this</user>"}
        {"step_index":1,"type":"PLANNER_RESPONSE","source":"MODEL","created_at":"2026-01-01T00:00:01Z","tool_calls":[{"name":"read","args":{"limit":2,"path":"a"}},{"name":"read","args":{"path":"b"}},{"name":"read","args":{"path":"a","limit":2}}]}
        {"step_index":2,"type":"GENERIC","source":"MODEL","created_at":"2026-01-01T00:00:02Z"}
        {"step_index":3,"type":"SYSTEM_MESSAGE","source":"SYSTEM","created_at":"2026-01-01T00:00:03Z"}
        {"step_index":4,"type":"GENERIC","source":"MODEL","created_at":"2026-01-01T00:00:04Z"}
        {"step_index":5,"type":"GENERIC","source":"MODEL","created_at":"2026-01-01T00:00:05Z"}

        """.write(to: url, atomically: true, encoding: .utf8)
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        let filler = Data(("{\"step_index\":6,\"type\":\"SYSTEM_MESSAGE\",\"content\":\"" + String(repeating: "x", count: 100_000) + "\"}\n").utf8)
        for _ in 0..<110 { try file.write(contentsOf: filler) }
        try file.write(contentsOf: Data(#"{"step_index":7,"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:07.125Z"}"#.utf8))
        try file.close()
        var replay = AgyTranscriptTimes.Replay()
        replay.messages = ["thought": "step-1", "reply": "step-7", "bad": "step-8"]
        replay.user("u", text: "check ")
        replay.user("u", text: "this")
        let a = AgyTranscriptTimes.Call(name: "read", args: ["path": "a", "limit": 2])
        replay.tools = [("a", a), ("extra", .init(name: "read", args: ["path": "absent"])),
                        ("b", .init(name: "read", args: ["path": "b"])), ("dup", a)]
        var items = ["u", "thought", "a", "b", "dup", "reply", "bad", "extra"].map {
            AgentFeedItem(id: $0, kind: .tool, timestampKnown: false)
        }
        let times = AgyTranscriptTimes.read(brainDir: dir, conversationID: "session")
        times.restore(&items, replay: replay, previous: [])
        let base = try Date("2026-01-01T00:00:00Z", strategy: .iso8601)
        XCTAssertEqual(items.map { $0.hasKnownTimestamp ? $0.timestamp.timeIntervalSince(base) : nil }, [0, 1, 2, 4, 5, 7.125, nil, nil])
        XCTAssertTrue(items.allSatisfy { $0.durationMs == nil })

        var live = items[2]
        live.timestamp = base.addingTimeInterval(2.5)
        live.durationMs = 310
        var tail = Array(items.dropFirst(2))
        for i in tail.indices { tail[i].timestampKnown = false }
        times.restore(&tail, replay: replay, previous: [live])
        XCTAssertEqual(tail[0].timestamp, live.timestamp)
        XCTAssertEqual(tail[0].durationMs, 310)
        XCTAssertEqual(tail[2].timestamp, base.addingTimeInterval(5))
    }

    func testMissingFileKeepsUnmatchedReplayUnknown() throws {
        let times = AgyTranscriptTimes.read(brainDir: try directory(), conversationID: "session")
        var replay = AgyTranscriptTimes.Replay()
        replay.messages["assistant"] = "step-1"
        var items = [AgentFeedItem(id: "assistant", kind: .assistant, timestampKnown: false)]
        times.restore(&items, replay: replay, previous: [])
        XCTAssertFalse(items[0].hasKnownTimestamp)
        XCTAssertNil(items[0].durationMs)
    }
}
