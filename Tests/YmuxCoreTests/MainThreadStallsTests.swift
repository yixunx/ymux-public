#if os(macOS)
import XCTest
@testable import YmuxMac

/// The short-stall log (#485): a stall of 100 ms or more gets a line, the first with the main
/// thread's stack; later ones within the gap only a line; an idle or briefly busy main thread
/// none.
final class MainThreadStallsTests: XCTestCase {
    private var folder: URL!
    override func setUp() { folder = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-stalls-" + UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }
    private var log: URL { folder.appendingPathComponent("main-thread-stalls.log") }
    private func text() -> String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }
    private func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }
    /// The main thread busy in this test for `seconds`, as a slow callout would keep it.
    private func busy(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { usleep(1000) }
    }

    @MainActor func testAStallIsLoggedWithItsStackAndContextThenOnlyAsALine() {
        let recorder = MainThreadStallRecorder(log: log, threshold: 0.1, interval: 0.02, sampleEvery: 0.01, minimumGap: 30)
        recorder.context = { duration in String(format: "noted after %.1f s", duration) }
        spin(0.1)
        busy(0.35)
        spin(1.2)
        busy(0.25)
        spin(0.2)
        recorder.flush()
        if let out = ProcessInfo.processInfo.environment["YMUX_STALL_LOG_COPY"] { try? text().write(toFile: out, atomically: true, encoding: .utf8) }
        let lines = text().split(separator: "\n").map(String.init)
        let stalls = lines.filter { $0.contains("main thread stalled") }
        XCTAssertEqual(stalls.count, 2, text())
        guard stalls.count == 2 else { return }
        XCTAssertTrue(stalls[0].contains("(noted after 0.3 s)") || stalls[0].contains("(noted after 0.4 s)"), stalls[0])
        let first = Double(stalls[0].components(separatedBy: "stalled ")[1].prefix { $0.isNumber }) ?? 0
        XCTAssertGreaterThanOrEqual(first, 340); XCTAssertLessThan(first, 600)
        // The first comes with samples of the main thread, in this test's busy loop.
        XCTAssertTrue(text().contains("samples of the main thread"), text())
        XCTAssertTrue(text().contains("busy") || text().contains("usleep") || text().contains("nanosleep") || text().contains("__semwait_signal"), text())
        XCTAssertEqual(text().components(separatedBy: "samples of the main thread").count, 2, "the second, within the gap, has no stacks")
    }

    @MainActor func testShortPassesAndAnIdleMainThreadAreNotLogged() {
        let recorder = MainThreadStallRecorder(log: log, threshold: 0.1, interval: 0.02, sampleEvery: 0.01)
        spin(0.2)
        for _ in 0..<10 { busy(0.03); spin(0.02) }
        spin(0.5)
        recorder.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), text())
    }

    /// At most a line a second: the stalls in between are counted into the next line.
    @MainActor func testManyStallsInASecondShareALine() {
        // A threshold no pass reaches, so only the stalls recorded here are logged.
        let recorder = MainThreadStallRecorder(log: log, threshold: 60, interval: 0.02, sampleEvery: 0.01, minimumGap: 30)
        recorder.record(duration: 0.12, now: 100)
        for (n, duration) in [0.11, 0.15, 0.13, 0.105].enumerated() { recorder.record(duration: duration, now: 100.1 + Double(n) * 0.2) }
        XCTAssertEqual(text().split(separator: "\n").count, 1, text())
        recorder.record(duration: 0.101, now: 101.05)
        recorder.record(duration: 0.2, now: 101.5)
        let stalls = text().split(separator: "\n").map(String.init)
        XCTAssertEqual(stalls.count, 2, text())
        guard stalls.count == 2 else { return }
        XCTAssertTrue(stalls[0].hasSuffix("main thread stalled 120 ms"), stalls[0])
        XCTAssertTrue(stalls[1].hasSuffix("main thread stalled 101 ms; 4 more since the last line, the longest 150 ms"), stalls[1])
        // The next second's line counts only what came after the last one.
        recorder.record(duration: 0.3, now: 102.1)
        XCTAssertTrue(text().hasSuffix("main thread stalled 300 ms; 1 more since the last line, the longest 200 ms\n"), text())
    }
}
#endif
