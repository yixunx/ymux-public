import XCTest
import Foundation

#if os(Linux)
/// ymuxd's crash log (#429, CYmuxdCrashLog): a crash in `serve` writes a record to its log
/// (the signal, the address, whether it was a stack overflow, a backtrace that symbolizes)
/// and still ends the process with the signal. These run the `ymuxd` this package built, with
/// `YMUXD_TEST_CRASH` making it crash a moment after it starts serving.
final class CrashLogTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crashlog-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    /// The `ymuxd` next to this test binary, which `swift test` builds with the rest of the package.
    private var ymuxd: String {
        get throws {
            let products = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
            let path = products.appendingPathComponent("ymuxd").path
            guard FileManager.default.isExecutableFile(atPath: path) else { throw XCTSkip("no ymuxd in \(products.path)") }
            return path
        }
    }

    private struct Run { let signal: Int32?; let status: Int32; let log: String }

    /// Runs `ymuxd <command>` with its own data and home folders until it ends.
    private func run(_ command: String, crash kind: String, environment extra: [String: String] = [:], timeout: TimeInterval = 60) throws -> Run {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try ymuxd)
        process.arguments = [command]
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("YMUX") && !$0.key.hasPrefix("XDG_") }
        environment["HOME"] = directory.appendingPathComponent("home").path
        environment["YMUXD_DATA"] = directory.appendingPathComponent("data").path
        environment["YMUXD_TEST_CRASH"] = kind
        environment["YMUXD_TEST_CRASH_DELAY"] = "0.2"
        environment["TMPDIR"] = directory.path
        process.environment = environment.merging(extra) { $1 }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("home"), withIntermediateDirectories: true)
        let logPath = directory.appendingPathComponent("stderr.log").path
        FileManager.default.createFile(atPath: logPath, contents: nil)
        let log = try XCTUnwrap(FileHandle(forWritingAtPath: logPath))
        process.standardError = log
        process.standardOutput = log
        try process.run()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { usleep(50_000) }
        if process.isRunning { process.terminate(); XCTFail("ymuxd \(command) with YMUXD_TEST_CRASH=\(kind) didn't end") }
        process.waitUntilExit()
        try? log.close()
        // `serve`'s own log is its stderr; `supervise` passes the file on to `serve`.
        var text = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        if let file = try? String(contentsOf: directory.appendingPathComponent("data/ymuxd.log"), encoding: .utf8) { text += file }
        return Run(signal: process.terminationReason == .uncaughtSignal ? process.terminationStatus : nil, status: process.terminationStatus, log: text)
    }

    private func record(_ log: String) -> [String] { log.split(separator: "\n").map(String.init).filter { $0.contains(" crash: ") } }
    private func frames(_ log: String) -> [String] { record(log).filter { $0.contains("crash:   #") } }

    /// The function names of the frames in the ymuxd binary, from llvm-symbolizer, if the image has it.
    private func symbolized(_ log: String) throws -> String? {
        guard let symbolizer = ["/usr/bin/llvm-symbolizer", "/usr/local/bin/llvm-symbolizer"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let addresses = frames(log).compactMap { line -> String? in
            guard let range = line.range(of: #"ymuxd\+0x[0-9a-f]+"#, options: .regularExpression) else { return nil }
            return String(line[range].dropFirst("ymuxd+".count))
        }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: symbolizer)
        process.arguments = ["--obj=\(try ymuxd)", "--functions=linkage"] + addresses
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    func testAWildPointerIsRecordedWithItsAddressAndABacktraceThatSymbolizes() throws {
        let result = try run("serve", crash: "wild")
        XCTAssertEqual(result.signal, SIGSEGV, result.log)
        XCTAssertTrue(result.log.contains("crash log: on"), result.log)
        let lines = record(result.log)
        XCTAssertTrue(lines.contains { $0.contains("crash: SIGSEGV (signal 11), si_code 1 (SEGV_MAPERR, address not mapped), fault address 0x7eadbeef0000") }, result.log)
        XCTAssertTrue(lines.contains { $0.contains("crash: thread ") && $0.contains("(main)") && $0.contains("binary /") }, result.log)
        XCTAssertTrue(lines.contains { $0.contains("crash: where: not a stack overflow: the address is in no mapping") }, result.log)
        XCTAssertTrue(lines.last?.contains("end of record; SIGSEGV goes on to end the process") ?? false, result.log)
        XCTAssertGreaterThan(frames(result.log).count, 3, result.log)
        if let names = try symbolized(result.log) {
            XCTAssertTrue(names.contains("ymuxd_crash_log_test_crash"), names)
            XCTAssertTrue(names.contains("scheduleTestCrash"), "a Swift caller: \(names)")
        }
    }

    func testAStackOverflowOnAThreadIsRecordedAsOne() throws {
        let result = try run("serve", crash: "pthread-overflow")
        XCTAssertEqual(result.signal, SIGSEGV, result.log)
        let lines = record(result.log)
        XCTAssertTrue(lines.contains { $0.contains("crash: thread ") && !$0.contains("(main)") }, result.log)
        XCTAssertTrue(lines.contains { $0.contains("crash: where: STACK OVERFLOW: the address is") && $0.contains("in its guard") }, result.log)
        XCTAssertTrue(lines.contains { $0.contains("frames not shown") }, "the recursion is too deep to list: \(result.log)")
        if let names = try symbolized(result.log) {
            XCTAssertTrue(names.contains("ymuxd_crash_log_recurse"), names)
            XCTAssertTrue(names.contains("recurse_on_thread"), "the bottom of the stack: \(names)")
        }
    }

    func testAStackOverflowOnTheMainThreadIsRecordedAsOne() throws {
        let result = try run("serve", crash: "main-overflow")
        XCTAssertEqual(result.signal, SIGSEGV, result.log)
        let lines = record(result.log)
        XCTAssertTrue(lines.contains { $0.contains("crash: thread ") && $0.contains("(main)") }, result.log)
        XCTAssertTrue(lines.contains { $0.contains("crash: where: STACK OVERFLOW") }, result.log)
    }

    func testABusErrorAndASentSignalAreRecorded() throws {
        let bus = try run("serve", crash: "bus")
        XCTAssertEqual(bus.signal, SIGBUS, bus.log)
        XCTAssertTrue(record(bus.log).contains { $0.contains("crash: SIGBUS (signal 7), si_code 2 (BUS_ADRERR") }, bus.log)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("data"))
        let sent = try run("serve", crash: "raise")
        XCTAssertEqual(sent.signal, SIGSEGV, sent.log)
        XCTAssertTrue(record(sent.log).contains { $0.contains("crash: SIGSEGV (signal 11), si_code -6 (SI_TKILL, sent by tgkill or raise) from pid ") }, sent.log)
    }

    func testASwiftRuntimeTrapKeepsItsMessageAndGetsABacktrace() throws {
        let result = try run("serve", crash: "swift-trap")
        #if arch(x86_64)
        XCTAssertEqual(result.signal, SIGILL, result.log)
        #else
        XCTAssertEqual(result.signal, SIGTRAP, result.log)
        #endif
        XCTAssertTrue(result.log.contains("Unexpectedly found nil while unwrapping an Optional value"), result.log)
        XCTAssertTrue(record(result.log).contains { $0.contains("end of record") }, result.log)
    }

    /// The supervisor still sees the signal (the handler hands it back) and restarts serve.
    func testTheSupervisorStillSeesTheSignalAndRestarts() throws {
        let result = try run("supervise", crash: "wild", environment: ["YMUXD_RESTART_DELAY": "0.1", "YMUXD_RESTART_LIMIT": "2"])
        XCTAssertNil(result.signal, result.log)
        let crashes = result.log.split(separator: "\n").filter { $0.contains("supervisor: serve (pid") && $0.contains("was killed by signal 11 (SIGSEGV)") }
        XCTAssertEqual(crashes.count, 2, "both runs crashed and were recorded: \(result.log)")
        XCTAssertEqual(record(result.log).filter { $0.contains("end of record") }.count, 2, result.log)
    }
}
#endif
