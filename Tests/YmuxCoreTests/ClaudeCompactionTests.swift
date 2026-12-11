import XCTest
@testable import YmuxCore

@MainActor final class ClaudeCompactionTests: XCTestCase {
    private let first = 1_800_000_000_000.0

    private func fixture(_ root: URL, existing: Bool = false) throws -> (Coordinator, URL, String) {
        let model = try Coordinator(directory: root.appendingPathComponent("data"))
        model.claudeProjectsDirectory = root.appendingPathComponent("projects")
        let workspace = root.appendingPathComponent("workspace")
        let folder = model.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(workspace.path))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcript = folder.appendingPathComponent("claude-thread.jsonl")
        if !existing {
            var lead = Session(projectID: workspace.path, title: "Lead", workspace: workspace.path, manager: true)
            lead.threadID = "claude-thread"; lead.modelChoice = ModelChoice(provider: .claude, model: "haiku", effort: "low")
            model.state.sessions = [lead]
            try Data().write(to: transcript)
        }
        let id = try XCTUnwrap(model.state.sessions.first?.id)
        model.claudePlugins[id] = root.appendingPathComponent("fixture-binding")
        return (model, transcript, id)
    }

    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("ymux-compact-463-" + UUID().uuidString) }
    private func request(_ model: Coordinator, _ id: String, _ op: String, _ extra: Object = [:]) async throws -> Object {
        let common: Object = ["threadId": "claude-thread", "binding": "fixture-binding"]
        return try await model.terminalCLIRequest(id, operation: op, body: common.merging(extra) { _, updated in updated })
    }

    private func accepted(_ model: Coordinator, _ id: String, _ at: Double, reported: Double? = nil) async throws {
        let fields = model.terminalContextFields(model.state.sessions[0])
        var body: Object = ["text": string(fields["context"]), "offeredAt": at, "sentAt": reported ?? at,
                            "receipt": "\(Int(at)).1", "turnId": "turn"]
        body["contextParts"] = fields["contextParts"]
        _ = try await request(model, id, "context", body)
    }
    private func append(_ line: String, to transcript: URL) throws {
        let handle = try FileHandle(forWritingTo: transcript)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
    }
    private func boundary(_ id: String, at: Double, sidechain: Bool = false) throws -> String {
        // An ISO 8601 timestamp as written by Claude, including milliseconds.
        let full = Date(timeIntervalSince1970: at / 1000).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        return jsonText(["type": "system", "subtype": "compact_boundary", "uuid": id,
                         "timestamp": full, "isSidechain": sidechain]) + "\n"
    }

    func testSkippedBoundaryAfterUsageAndSecondCompactionWithoutNotice() async throws {
        let dir = root()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, transcript, id) = try fixture(dir)
        _ = try await request(model, id, "ready")
        try await accepted(model, id, first)
        let previous = model.state.sessions[0].claudeHeldContext
        _ = try await request(model, id, "hook-skipped", ["event": "session.compact", "by": "fixture"])
        let before = try await request(model, id, "prompt", ["text": "between the notice and the boundary"])
        XCTAssertNil(before["compactedAt"])
        XCTAssertEqual(model.state.sessions[0].claudeHeldContext, previous)
        XCTAssertEqual(model.sessionInfo(model.state.sessions[0])["skippedClaudeHooks"] as? [String], ["session.compact (fixture)"])

        model.state.sessions[0].handoffContext = "New text before the actual boundary"
        try await accepted(model, id, first + 1000)
        let row = try boundary("auto-1", at: first + 2000)
        try append(String(row.dropLast()), to: transcript)
        let partial = try await request(model, id, "context-check")
        XCTAssertNil(partial["compactedAt"], "A partial write cannot consume the boundary")
        let usage = #"{"type":"assistant","isSidechain":false,"message":{"usage":{"input_tokens":47}}}"#
        try append("\n" + usage + "\n", to: transcript)
        let after = try await request(model, id, "prompt", ["text": "after auto-compaction"])
        XCTAssertEqual(after["compactedAt"] as? Double, first + 2000)
        XCTAssertTrue(string(after["context"]).contains("New text before the actual boundary"))
        XCTAssertNil(model.state.sessions[0].claudeHeldContext)
        try await accepted(model, id, first + 3000)
        XCTAssertEqual(model.state.sessions[0].contextHistory?.pending?.last?.report.reasons, ["The conversation was compacted."])

        try append(try boundary("auto-2", at: first + 4000), to: transcript)
        let next = try await request(model, id, "context-check")
        XCTAssertEqual(next["compactedAt"] as? Double, first + 4000)
        XCTAssertNil(model.state.sessions[0].claudeHeldContext)
        try await accepted(model, id, first + 5000)
        let check = try await request(model, id, "context-check")
        XCTAssertEqual(check["compactedAt"] as? Double, first + 4000)
        XCTAssertNotNil(model.state.sessions[0].claudeHeldContext)
        XCTAssertEqual(model.state.sessions[0].contextHistory?.pending?.filter { $0.report.reasons == ["The conversation was compacted."] }.count, 2)
    }

    func testHookAndLateBoundaryCountOnceAndSidechainDoesNotCount() async throws {
        let dir = root()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, transcript, id) = try fixture(dir)
        _ = try await request(model, id, "ready")
        try await accepted(model, id, first)
        _ = try await request(model, id, "context", ["text": NSNull(), "compactStartedAt": first + 1000, "compactedAt": first + 1500])
        XCTAssertNil(model.state.sessions[0].claudeHeldContext)
        try await accepted(model, id, first + 2000)
        try append(try boundary("manual", at: first + 1400) + boundary("sidechain", at: first + 3000, sidechain: true), to: transcript)
        let check = try await request(model, id, "context-check")
        XCTAssertEqual(check["compactedAt"] as? Double, first + 1500)
        XCTAssertNotNil(model.state.sessions[0].claudeHeldContext)
        XCTAssertEqual(model.state.sessions[0].contextHistory?.pending?.map(\.report.reasons), [["The conversation was compacted."]])

        try append(try boundary("before-late-hook", at: first + 4000), to: transcript)
        _ = try await request(model, id, "context-check")
        try await accepted(model, id, first + 4500)
        _ = try await request(model, id, "context", ["text": NSNull(), "compactStartedAt": first + 3500, "compactedAt": first + 5000])
        let afterLateHook = try await request(model, id, "context-check")
        XCTAssertEqual(afterLateHook["compactedAt"] as? Double, first + 4000)
        XCTAssertNotNil(model.state.sessions[0].claudeHeldContext)
    }

    func testCompactionWhileClosedAndUnreadableTranscript() async throws {
        let dir = root()
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript: URL
        do {
            let (model, path, id) = try fixture(dir)
            transcript = path
            _ = try await request(model, id, "ready")
            try await accepted(model, id, first)
            try model.persist()
            model.flushSaves()
        }
        try append(try boundary("offline", at: first + 1000), to: transcript)
        let (reopened, _, id) = try fixture(dir, existing: true)
        let ready = try await request(reopened, id, "ready")
        XCTAssertNil(ready["heldContext"])
        XCTAssertEqual(reopened.state.sessions[0].contextHistory?.loss, .compacted)
        try await accepted(reopened, id, first + 2000)
        try FileManager.default.removeItem(at: transcript)
        try FileManager.default.createDirectory(at: transcript, withIntermediateDirectories: false)
        let unreadable = try await request(reopened, id, "ready")
        XCTAssertNotNil(unreadable["heldContext"])
        XCTAssertNil(reopened.state.sessions[0].contextHistory?.loss)
        reopened.flushSaves()
    }

    func testNativeToolAfterMidTurnBoundaryClearsSeenStateAndLateReceiptStaysLost() async throws {
        let dir = root()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, transcript, id) = try fixture(dir)
        _ = try await request(model, id, "ready")
        try await accepted(model, id, first)
        let session = model.state.sessions[0]
        model.state.sessions[0].seenReview = SeenReview(threadID: session.threadID, messages: ["old"])
        model.state.sessions[0].seenDiscussion = SeenDiscussion(threadID: session.threadID, goalID: "goal", through: "old", also: nil)
        model.state.sessions[0].activeTurn = "running"
        try append(try boundary("auto", at: first + 2000), to: transcript)
        _ = try await request(model, id, "tool", ["name": "ymux_read_inbox", "id": "read-after-boundary", "arguments": [:] as Object])
        _ = try await request(model, id, "result", ["id": "read-after-boundary"])
        XCTAssertNil(model.state.sessions[0].seenReview)
        XCTAssertNil(model.state.sessions[0].seenDiscussion)
        XCTAssertEqual(model.state.sessions[0].activeTurn, "running")
        try await accepted(model, id, first + 1000, reported: first + 3000)
        XCTAssertNil(model.state.sessions[0].claudeHeldContext, "Receipt time is later than the boundary, but the actual offer was before it")
        XCTAssertEqual(model.state.sessions[0].contextHistory?.loss, .compacted)
    }

    func testLargeTranscriptOnlyReadsAppendedRowsAndMeasuresPromptCost() async throws {
        let dir = root()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, transcript, id) = try fixture(dir)
        let payload = #"{"type":"user","message":{"content":""# + String(repeating: "x", count: 256 * 1024) + #""}}"# + "\n"
        let handle = try FileHandle(forWritingTo: transcript)
        for _ in 0..<256 { try handle.write(contentsOf: Data(payload.utf8)) }
        try handle.close()
        try await accepted(model, id, first)
        let session = model.state.sessions[0], clock = ContinuousClock()
        let start = clock.now
        let cold = await model.claudeCompactionScanner.read(sessionID: id, threadID: session.threadID, workspace: session.workspace, projects: model.claudeProjectsDirectory)
        let coldTime = start.duration(to: clock.now)
        XCTAssertEqual(cold?.bytes, ClaudeCompactionScanner.tailLimit)
        let prefix = #"{"type":"assistant","message":{"usage":{"input_tokens":300}}}"# + "\n"
        var elapsed: [Double] = []
        for n in 0..<100 {
            try append(prefix, to: transcript)
            let started = clock.now
            _ = try await request(model, id, "context-check")
            let components = started.duration(to: clock.now).components
            elapsed.append(Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15)
            if n == 99 {
                let unchanged = await model.claudeCompactionScanner.read(sessionID: id, threadID: session.threadID, workspace: session.workspace, projects: model.claudeProjectsDirectory)
                XCTAssertEqual(unchanged?.bytes, 0)
                try append(prefix, to: transcript)
                let delta = await model.claudeCompactionScanner.read(sessionID: id, threadID: session.threadID, workspace: session.workspace, projects: model.claudeProjectsDirectory)
                XCTAssertEqual(delta?.bytes, prefix.utf8.count)
            }
        }
        elapsed.sort()
        print("CLAUDE_COMPACTION_PERF transcriptBytes=\(payload.utf8.count * 256) coldBytes=\(cold?.bytes ?? -1) cold=\(coldTime) warmMs p50=\(elapsed[49]) p95=\(elapsed[94]) max=\(elapsed[99])")
    }
}
