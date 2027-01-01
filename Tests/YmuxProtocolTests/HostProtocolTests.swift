import XCTest
import YmuxProtocol

/// The wire format and the faulty test pipe, without a host.
final class HostProtocolTests: XCTestCase {
    func testApprovalFieldsRoundTripAndDecodeOlderHosts() throws {
        let decode = HostJSON.decoder(), encode = HostJSON.encoder()
        let old = Data(#"{"sessionID":"s","title":"Manager","provider":"codex","phase":"idle","phaseTitle":"Idle","running":false,"clears":0,"total":0}"#.utf8)
        var manager = try decode.decode(HostAPI.ManagerState.self, from: old)
        XCTAssertNil(manager.pendingRequests)
        let legacy = Data(#"{"id":"a","sessionID":"s","agentName":"Agent","method":"agy/requestPermission","title":"Run","detail":"","suggestions":[{"id":"tool","label":"Tool","pattern":"command(ls)"}],"options":[],"questions":[{"id":"q","text":"Name","choices":[{"label":"x"}],"multiple":false,"secret":false}]}"#.utf8)
        var card = try decode.decode(HostAPI.PendingApproval.self, from: legacy)
        XCTAssertNil(card.target)
        XCTAssertNil(card.suggestions?.first?.patterns)
        XCTAssertNil(card.questions?.first?.choices.first?.preview)
        card.suggestions?[0].patterns = ["command(ls)", "command(tail)"]
        card.questions?[0].choices[0].preview = "example"
        card.target = "docs / read"
        manager.pendingRequests = [card]
        XCTAssertEqual(try decode.decode(HostAPI.ManagerState.self, from: encode.encode(manager)), manager)
        XCTAssertTrue(AgyRuleSyntax.isValid(" command(=git log | tail) "))
        XCTAssertFalse(AgyRuleSyntax.isValid("command()"))
    }

    func testPiAndUnknownProviderStringsDoNotBreakGoalManagerOrModelDecoding() throws {
        for provider in ["pi", "future-harness"] {
            let session = HostAPI.SessionSummary(id: "s", title: "Lead", isLead: true, provider: provider, model: "vendor/model", phase: "idle", phaseTitle: "Idle")
            let manager = HostAPI.ManagerState(sessionID: "s", title: "Manager", provider: provider, model: "vendor/model", phase: "idle", phaseTitle: "Idle", running: false, clears: 0, total: 0)
            let model = HostAPI.ModelRef(provider: provider, model: "vendor/model", effort: "low")
            XCTAssertEqual(try HostJSON.decoder().decode(HostAPI.SessionSummary.self, from: HostJSON.encoder().encode(session)).provider, provider)
            XCTAssertEqual(try HostJSON.decoder().decode(HostAPI.ManagerState.self, from: HostJSON.encoder().encode(manager)).provider, provider)
            XCTAssertEqual(try HostJSON.decoder().decode(HostAPI.ModelRef.self, from: HostJSON.encoder().encode(model)).provider, provider)
        }
    }

    func testModelRefreshWarningsAreOptionalAndOlderClientsIgnoreThem() throws {
        let old = Data(#"{"models":[]}"#.utf8)
        XCTAssertNil(try HostJSON.decoder().decode(HostAPI.Models.self, from: old).warnings)
        let encoded = try HostJSON.encoder().encode(HostAPI.Models(models: [], warnings: ["Pi: query failed"]))
        struct OldModels: Decodable { let models: [HostAPI.Model] }
        XCTAssertEqual(try HostJSON.decoder().decode(OldModels.self, from: encoded).models, [])
        XCTAssertEqual(try HostJSON.decoder().decode(HostAPI.Models.self, from: encoded).warnings, ["Pi: query failed"])
    }

    func testWireDateRoundsAndPreservesTheLastMillisecond() throws {
        let last = Data(#""2026-12-29T05:04:07.999Z""#.utf8)
        let date = try HostJSON.decoder().decode(Date.self, from: last)
        XCTAssertEqual(try HostJSON.encoder().encode(date), last)
        XCTAssertEqual(try HostJSON.encoder().encode(date.addingTimeInterval(0.0009)), Data(#""2026-12-29T05:04:08.000Z""#.utf8))
    }

    func testMessagesRoundTripWithDatesToTheMillisecond() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000.123)
        let entry = HostAPI.Entry(id: "e", author: "You", authorID: "human", kind: "reply", markdown: "**hi**\nthere", actions: [], quotedAction: nil,
                                  createdAt: date, editedAt: nil, deletedAt: nil, revision: 0)
        let data = try HostJSON.encoder().encode(HostAPI.DiscussionAppended(revision: 3, goalID: "g", entries: [entry]))
        let line = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(line.contains("\n"), "one message per line")
        XCTAssertTrue(line.contains("\"createdAt\":\"2027-01-15T08:00:00.123Z\""), line)
        let back = try HostJSON.decoder().decode(HostAPI.DiscussionAppended.self, from: data)
        XCTAssertEqual(back.entries[0].markdown, "**hi**\nthere")
        XCTAssertEqual(back.entries[0].createdAt.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertNoThrow(try HostJSON.decoder().decode(HostAPI.Check.self, from: Data(#"{"id":"c","condition":"x","method":"y","nextCheck":"2027-01-15T08:00:00Z"}"#.utf8)), "whole seconds decode too")
    }

    private func received(_ end: HostConnection, _ count: Int) async -> [String] {
        var lines: [String] = []
        for _ in 0..<count { guard let line = await end.receive() else { break }; lines.append(line) }
        return lines
    }

    func testThePipeLosesRepeatsReordersAndDelaysLines() async {
        let pipe = MemoryPipe(toClient: { line, _ in
            switch line { case "drop": .drop; case "twice": .duplicate; case "swap": .holdForNext; case "late": .delay(0.05); default: .deliver }
        })
        for line in ["a", "drop", "twice", "swap", "b", "late", "c"] { pipe.host.send(line) }
        let lines = await received(pipe.client, 7)
        XCTAssertEqual(lines, ["a", "twice", "twice", "b", "swap", "c", "late"])
        pipe.client.send("to host")
        let toHost = await pipe.host.receive()
        XCTAssertEqual(toHost, "to host")
    }

    func testACutEndsBothSidesAndLosesWhatFollows() async {
        let pipe = MemoryPipe(toHost: { line, _ in line == "cut" ? .cut : .deliver })
        let waiting = Task { await pipe.client.receive() }
        pipe.client.send("cut")
        let host = await pipe.host.receive(), client = await waiting.value
        XCTAssertNil(host); XCTAssertNil(client); XCTAssertTrue(pipe.isClosed)
        pipe.host.send("after")
        let after = await pipe.client.receive()
        XCTAssertNil(after)
    }

    func testAgentFeedItemToolOutputFieldsAreBackwardCompatible() throws {
        // Legacy payload without outputFile / outputTruncated / outputTotalChars / outputFileBytes decodes cleanly.
        let legacy = Data(#"{"id":"t1","kind":"tool","text":"call_mcp_tool","title":"ymux_read_goal","subtitle":"ymux_4efdf013","output":"ok","timestamp":"2027-01-15T08:00:00.000Z"}"#.utf8)
        let decoded = try HostJSON.decoder().decode(AgentFeedItem.self, from: legacy)
        XCTAssertEqual(decoded.id, "t1")
        XCTAssertEqual(decoded.output, "ok")
        XCTAssertNil(decoded.outputFile)
        XCTAssertNil(decoded.outputTruncated)
        XCTAssertNil(decoded.outputTotalChars)
        XCTAssertNil(decoded.outputFileBytes)

        // New fields round-trip cleanly and older decoders ignore them.
        let rich = AgentFeedItem(
            id: "t2",
            kind: .tool,
            text: "call_mcp_tool",
            title: "ymux_read_goal",
            subtitle: "ymux_4efdf013",
            toolStatus: .completed,
            output: "{\"goal\":1}",
            outputFile: "/tmp/steps/24/output.txt",
            outputTruncated: true,
            outputTotalChars: 49_038,
            outputFileBytes: 49_038
        )
        let encoded = try HostJSON.encoder().encode(rich)
        let roundTripped = try HostJSON.decoder().decode(AgentFeedItem.self, from: encoded)
        XCTAssertEqual(roundTripped.outputFile, "/tmp/steps/24/output.txt")
        XCTAssertEqual(roundTripped.outputTruncated, true)
        XCTAssertEqual(roundTripped.outputTotalChars, 49_038)
        XCTAssertEqual(roundTripped.outputFileBytes, 49_038)
    }

    func testAgentFeedItemArgumentsAndTimestampKnownAreBackwardCompatible() throws {
        // Legacy payload lacking `arguments` and `timestampKnown` decodes cleanly;
        // missing `timestampKnown` defaults to known (`hasKnownTimestamp == true`).
        let legacy = Data(#"{"id":"t-old","kind":"tool","text":"run_command","title":"Status","timestamp":"2027-01-15T08:00:00.000Z"}"#.utf8)
        let decoded = try HostJSON.decoder().decode(AgentFeedItem.self, from: legacy)
        XCTAssertNil(decoded.arguments)
        XCTAssertNil(decoded.timestampKnown)
        XCTAssertTrue(decoded.hasKnownTimestamp)

        // New fields round-trip cleanly (including explicit `timestampKnown: false` for replays).
        let replayed = AgentFeedItem(
            id: "t-new",
            kind: .tool,
            text: "run_command",
            title: "Run tests",
            subtitle: "swift test",
            toolStatus: .completed,
            arguments: "CommandLine: swift test\nBypassSandbox: false",
            timestamp: Date(timeIntervalSince1970: 1_800_000_000),
            timestampKnown: false
        )
        let encoded = try HostJSON.encoder().encode(replayed)
        let back = try HostJSON.decoder().decode(AgentFeedItem.self, from: encoded)
        XCTAssertEqual(back.arguments, "CommandLine: swift test\nBypassSandbox: false")
        XCTAssertEqual(back.timestampKnown, false)
        XCTAssertFalse(back.hasKnownTimestamp)

        // Older decoders without these optional properties ignore them cleanly.
        struct LegacyFeedItem: Decodable {
            let id: String
            let kind: AgentFeedItem.Kind
            let text: String
        }
        let legacyDecoded = try HostJSON.decoder().decode(LegacyFeedItem.self, from: encoded)
        XCTAssertEqual(legacyDecoded.id, "t-new")
        XCTAssertEqual(legacyDecoded.text, "run_command")
    }
}
