import XCTest
@testable import YmuxCore
import YmuxProtocol

final class UsageLimitTests: XCTestCase {
    func testCodexMultipleBucketsAndNoDuplicateDefault() throws {
        let defaults: Object = [
            "limitId": "codex",
            "primary": ["usedPercent": 32, "windowDurationMins": 300, "resetsAt": 1_800_000_000],
            "secondary": ["usedPercent": 100, "windowDurationMins": 10080]
        ]
        let spark: Object = ["limitName": "Spark", "primary": ["usedPercent": 4, "windowDurationMins": 60]]
        let rows = UsageParser.codex(["rateLimits": defaults, "rateLimitsByLimitId": ["codex": defaults, "spark": spark]])
        XCTAssertEqual(rows.map(\.label), ["5h", "Weekly", "1h"])
        XCTAssertEqual(rows.map(\.remainingPercent), [68, 0, 96])
        XCTAssertEqual(rows.last?.group, "Spark")
        XCTAssertEqual(rows.first?.resetsAt, Date(timeIntervalSince1970: 1_800_000_000))
        let merged = UsageParser.codex(["rateLimits": ["primary": ["usedPercent": 32]], "rateLimitsByLimitId": ["codex": defaults]])
        XCTAssertEqual(merged.map(\.label), ["5h", "Weekly"])
        let mapOnly = UsageParser.codex(["rateLimitsByLimitId": ["alpha": ["primary": ["usedPercent": 10]], "codex": defaults]])
        XCTAssertEqual(mapOnly.map(\.remainingPercent), [68, 0, 90])
        XCTAssertTrue(UsageParser.codex(["rateLimits": ["primary": ["usedPercent": true]]]).isEmpty)
        XCTAssertEqual(UsageParser.codex(["rate_limits_by_limit_id": ["codex": defaults]]).count, 2)
    }

    func testAgyGroupsFractionsAndResetDates() throws {
        let data = Data(#"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"display_name":"Gemini Models","buckets":[
            {"window":"FIVE_HOUR","remaining_fraction":0.343,"reset_time":"2027-01-02T03:00:00.000Z"},
            {"window":"weekly","remaining_fraction":0,"reset_time":"2027-01-02T03:00:00Z"},
            {"window":"weekly","disabled":true,"remaining_fraction":0.1}]},
          {"name":"Claude and GPT models","buckets":[
            {"bucket_id":"3p-5h","remaining":{"remaining_fraction":1}},
            {"bucket_id":"3p-weekly","remaining_fraction":0.48},
            {"window":"weekly","remaining_fraction":1.1},{"window":"session"}]}]}}}
        """#.utf8)
        let rows = try UsageParser.agy(data)
        XCTAssertEqual(rows.map(\.remainingPercent), [34, 0, 100, 48])
        XCTAssertEqual(rows.map(\.label), ["5h", "Weekly", "5h", "Weekly"])
        guard rows.count == 4 else { return }
        XCTAssertEqual(rows[3].group, "Claude and GPT models")
        XCTAssertNotNil(rows[0].resetsAt)
        XCTAssertEqual(rows[0].resetsAt, rows[1].resetsAt)
        XCTAssertThrowsError(try UsageParser.agy(Data(#"{"status":"FAILED","error":"private"}"#.utf8)))
        XCTAssertThrowsError(try UsageParser.agy(Data("noise".utf8)))
    }

    func testClaudePanelANSITimeZoneAndYearBoundary() throws {
        let now = try Date("2026-12-31T22:00:00Z", strategy: .iso8601)
        let rows = UsageParser.claude("""
        Context 81% remaining
        \u{1b}[2JCurrent\u{1b}[1Csession\u{1b}[0m
        ▓░░ 23% used · Resets 8:30pm (America/New_York)
        \u{1b}[6;1HCurrentweek(all models)
        35 % left
        Resets Jan 2, 11am (UTC) · day 3 of 7
        Current week (Sonnet only) 3.0% consumed
        Resets Jan 3 at 19:00 (UTC)
        Extra usage 100% used
        What's contributing to your limits usage? 99% used
        """, now: now)
        XCTAssertEqual(rows.map(\.remainingPercent), [77, 35, 97])
        guard rows.count == 3 else { return }
        XCTAssertEqual(rows[2].group, "Sonnet only")
        XCTAssertEqual(rows[0].resetsAt, try Date("2027-01-01T01:30:00Z", strategy: .iso8601))
        XCTAssertEqual(rows[1].resetsAt, try Date("2027-01-02T11:00:00Z", strategy: .iso8601))
        XCTAssertEqual(rows[2].resetsAt, try Date("2027-01-03T19:00:00Z", strategy: .iso8601))
        XCTAssertTrue(UsageParser.claude("Current session\nLoading…\nExtra usage\n35% used").isEmpty)
        let relative = UsageParser.claude("Current session 49% spent Resets in 1h 12m", now: now)
        XCTAssertEqual(relative.first?.remainingPercent, 51)
        XCTAssertEqual(relative.first?.resetsAt, now.addingTimeInterval(4320))
        XCTAssertTrue(UsageParser.claude("Error fetching usage. Context 90% remaining").isEmpty)
        XCTAssertEqual(UsageParser.claude("Current week 42% remaining").first?.label, "Weekly")
    }

    func testClaudeBackoffIsIndependentAndSuccessfulValuesAreRetained() {
        var monitor = UsageMonitor()
        let start = Date()
        let windows = [UsageParser.Window(label: "Weekly", remainingPercent: 8)]
        monitor.finish(.claude, result: .success(windows), now: start)
        XCTAssertFalse(monitor.due(.claude, manual: true, now: start.addingTimeInterval(59)))
        XCTAssertTrue(monitor.due(.claude, manual: true, now: start.addingTimeInterval(60)))
        XCTAssertFalse(monitor.due(.claude, manual: false, now: start.addingTimeInterval(899)))
        XCTAssertTrue(monitor.due(.claude, manual: false, now: start.addingTimeInterval(900)))
        for delay in [900, 1800, 3600, 7200, 14400, 14400] {
            monitor.finish(.claude, result: .failure(YmuxError.message("Timed out")), now: start)
            XCTAssertTrue(monitor.due(.agy, manual: false, now: start))
            XCTAssertFalse(monitor.due(.claude, manual: true, now: start.addingTimeInterval(Double(delay - 1))))
            XCTAssertTrue(monitor.due(.claude, manual: false, now: start.addingTimeInterval(Double(delay))))
        }
        let row = monitor.limits.providers.first { $0.id == "claude" }
        XCTAssertEqual(row?.windows, windows)
        XCTAssertEqual(row?.updatedAt, start)
        XCTAssertEqual(row?.error, "Timed out")
        monitor.finish(.claude, result: .success(windows), now: start)
        XCTAssertFalse(monitor.limits.hasError)
        XCTAssertTrue(monitor.due(.claude, manual: true, now: start.addingTimeInterval(60)))
    }

    private func script(_ body: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("cli")
        try ("#!/bin/sh\n" + body + "\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    func testAgyCommandAndTimeout() throws {
        let executable = try script(#"""
        [ "$*" = 'usage --json' ] && [ "$AGY_CLI_DISABLE_AUTO_UPDATE" = true ] || exit 1
        if read line; then exit 2; fi
        echo '{"command":{"data":{"groups":[{"buckets":[{"window":"weekly","remaining_fraction":0.8}]}]}}}'
        """#)
        XCTAssertEqual(try UsageProbe.agy(executable.path).first?.remainingPercent, 80)
        let stalled = try script("sleep 10")
        XCTAssertThrowsError(try UsageProbe.agy(stalled.path, timeout: 0.2)) { XCTAssertTrue($0.localizedDescription.contains("timed out")) }
    }

    func testClaudeDoesNotTrustFoldersOrExposeTerminalOutput() async throws {
        let file = try script(#"""
        printf 'Quick safety check: ❯ Yes, I trust this folder. private-marker'
        stty raw -echo
        dd bs=1 count=1 of=key 2>/dev/null
        """#)
        let folder = file.deletingLastPathComponent()
        do {
            _ = try await UsageProbe.claude(file.path, directory: folder, timeout: 2)
            XCTFail("Unexpected success")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("folder trust"))
            XCTAssertFalse(error.localizedDescription.contains("private-marker"))
        }
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("key")), Data([0x1b]))
    }

    func testClaudeRealPTYWaitsForGracefulExitOnSuccessAndTimeout() async throws {
        for success in [true, false] {
            let panel = success ? "Current session 9% used" : "Loading…"
            let executable = try script("""
            [ -t 0 ] && [ -t 1 ] || exit 2
            printf '❯ '
            read line
            [ "$line" = /usage ] || exit 3
            echo '\(panel)'
            read line
            case "$line" in */exit) sleep 0.3; touch saved;; esac
            """)
            let folder = executable.deletingLastPathComponent()
            do {
                let result = try await UsageProbe.claude(executable.path, directory: folder, timeout: success ? 5 : 1.2)
                XCTAssertTrue(success)
                XCTAssertEqual(result.first?.remainingPercent, 91)
            } catch {
                XCTAssertFalse(success, error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains("timed out"))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("saved").path))
        }
    }
}
