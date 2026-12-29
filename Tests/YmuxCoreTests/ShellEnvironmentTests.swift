import XCTest
@testable import YmuxCore

final class ShellEnvironmentTests: XCTestCase {
    func testLoginAndInteractiveExportsSurviveStartupNoise() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "export YMUX_TEST_LOGIN=login\nexport FROM_PARENT=$YMUX_AGY_CONNECTION\nexport YMUX_AGY_HELPER=old\necho startup-banner\n".write(to: root.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
        try "export YMUX_TEST_INTERACTIVE='dummy=value\nsecond line'\n".write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let result = try ShellEnvironment.load(shell: "/bin/zsh", base: ["PATH": "/usr/bin:/bin", "ZDOTDIR": root.path, "YMUX_AGY_CONNECTION": "old"])
        XCTAssertEqual(result["FROM_PARENT"], "")
        XCTAssertNil(result["YMUX_AGY_HELPER"])
        XCTAssertEqual(result["YMUX_TEST_LOGIN"], "login")
        XCTAssertEqual(result["YMUX_TEST_INTERACTIVE"], "dummy=value\nsecond line")
        XCTAssertNil(result["startup-banner"])
    }
    /// A job that startup files start in the background doesn't outlive the load (#209).
    func testBackgroundJobsFromStartupFilesDontOutliveTheLoad() throws {
        // The second job also keeps the output pipe open, which must not block loading.
        for holdsPipe in [false, true] { try backgroundJobCheck(holdsPipe: holdsPipe) }
    }
    private func backgroundJobCheck(holdsPipe: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = "ymux-209-" + UUID().uuidString
        let rc = "export YMUX_TEST_RC=rc\n{ exec -a \(marker) /bin/sleep 600 } >/dev/null 2>&1 &\n" + (holdsPipe ? "{ exec -a \(marker) /bin/sleep 600 } &\n" : "")
        try rc.write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let result = try ShellEnvironment.load(shell: "/bin/zsh", base: ["PATH": "/usr/bin:/bin", "ZDOTDIR": root.path])
        XCTAssertEqual(result["YMUX_TEST_RC"], "rc")
        Thread.sleep(forTimeInterval: 0.3)
        let ps = Process(); let out = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps"); ps.arguments = ["-axo", "pid=,command="]; ps.standardOutput = out
        try ps.run(); let listing = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); ps.waitUntilExit()
        let leftovers = listing.split(separator: "\n").filter { $0.contains(marker) && !$0.contains("/bin/ps") }
        for line in leftovers { if let pid = Int32(line.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") { kill(pid, SIGKILL) } }
        XCTAssertEqual(leftovers, [], "holdsPipe=\(holdsPipe)")
    }
    func testMalformedOutputDoesNotLeakValues() {
        XCTAssertThrowsError(try ShellEnvironment.parse(Data("dummy-secret".utf8), marker: "absent")) { error in
            XCTAssertFalse(error.localizedDescription.contains("dummy-secret"))
        }
    }
    func testBlockingStartupIsBounded() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "while true; do :; done\n".write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let start = Date()
        XCTAssertThrowsError(try ShellEnvironment.load(shell: "/bin/zsh", base: ["PATH": "/usr/bin:/bin", "ZDOTDIR": root.path], timeout: 0.2)) { error in
            XCTAssertTrue(error.localizedDescription.contains("timed out"))
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }
}
