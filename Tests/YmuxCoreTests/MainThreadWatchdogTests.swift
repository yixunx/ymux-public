#if os(macOS)
import XCTest
@testable import YmuxMac

/// The main-thread watchdog (#481): a block is logged with the main thread's stack and its
/// end, an idle main thread is not, and the log stays bounded.
final class MainThreadWatchdogTests: XCTestCase {
    private var folder: URL!
    override func setUp() { folder = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-watchdog-" + UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }
    private var log: URL { folder.appendingPathComponent("main-thread.log") }
    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    /// Runs the main run loop, which the watchdog sees pass and sleep.
    private func spin(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    func testABlockedMainThreadIsLoggedWithItsStackAndItsEnd() {
        let watchdog = MainThreadWatchdog(log: log, threshold: 0.4, interval: 0.1)
        spin(0.3)
        usleep(1_500_000)
        spin(10) { text(log).contains("ran again") }
        watchdog.flush()
        let logged = text(log)
        XCTAssertTrue(logged.contains("main thread blocked since"), logged)
        XCTAssertTrue(logged.contains("Thread main"), logged)
        // The stack shows where the main thread was: sleeping, called from this test.
        XCTAssertTrue(["usleep", "nanosleep", "__semwait_signal"].contains { logged.contains($0) }, logged)
        XCTAssertTrue(logged.contains("main thread ran again after"), logged)
        XCTAssertEqual(logged.components(separatedBy: "main thread blocked since").count, 2, "one block, logged once")
    }

    func testAnIdleMainThreadIsNotLogged() {
        let watchdog = MainThreadWatchdog(log: log, threshold: 0.3, interval: 0.1)
        spin(1.2)
        watchdog.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), text(log))
    }

    func testTheLogStaysUnderItsLimit() {
        let watchdog = MainThreadWatchdog(log: log, threshold: 60, interval: 60, limit: 2_000)
        for i in 0..<200 { watchdog.note("line \(i) " + String(repeating: "x", count: 40)) }
        watchdog.flush()
        let size = { (url: URL) in (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0 }
        XCTAssertLessThanOrEqual(size(log), 2_000)
        XCTAssertLessThanOrEqual(size(log.appendingPathExtension("1")), 2_000)
        XCTAssertTrue(text(log).contains("line 199"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.appendingPathExtension("1").appendingPathExtension("1").path))
    }
}
#endif
