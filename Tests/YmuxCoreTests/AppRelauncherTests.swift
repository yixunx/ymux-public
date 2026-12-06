#if os(macOS)
import XCTest
import Darwin
@testable import YmuxMac

/// The relauncher that starts ymux again after a restart (#289). The app is played by a
/// `sleep` process and `open` by a script that writes down its arguments, so nothing real
/// is opened.
final class AppRelauncherTests: XCTestCase {
    private var root: URL!
    private var processes: [Process] = []
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-relauncher-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() {
        for p in processes where p.isRunning { p.terminate() }
        try? FileManager.default.removeItem(at: root)
    }
    /// A stand-in for the running app.
    private func app() throws -> Process {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["60"]
        try p.run(); processes.append(p); return p
    }
    /// A stand-in for `open`: appends its arguments to `opened`, failing the first `failures` times.
    private func opener(failures: Int = 0) throws -> (command: [String], opened: URL) {
        let opened = root.appendingPathComponent("opened"), count = root.appendingPathComponent("count")
        let script = root.appendingPathComponent("fake-open")
        try """
        #!/bin/sh
        n=$(cat "\(count.path)" 2>/dev/null || echo 0); n=$((n + 1)); echo $n > "\(count.path)"
        if [ $n -le \(failures) ]; then echo "fake open failed"; exit 1; fi
        echo "$@" >> "\(opened.path)"
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return ([script.path, "-g", "/Applications/ymux Dev.app"], opened)
    }
    private func waitFor(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if condition() { return true }; usleep(50_000) }
        return condition()
    }
    private var log: URL { root.appendingPathComponent("restart.log") }
    private func logText() -> String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }

    func testItOpensTheAppOnlyAfterTheOldProcessHasExited() throws {
        let old = try app(), fake = try opener()
        let relauncher = try AppRelauncher.start(pid: old.processIdentifier, log: log, timeout: 30, command: fake.command)
        XCTAssertEqual(getsid(relauncher), relauncher, "its own session, out of the app's process group")
        usleep(800_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fake.opened.path), "not while the app runs")
        old.terminate()
        XCTAssertTrue(waitFor(5) { FileManager.default.fileExists(atPath: fake.opened.path) }, logText())
        XCTAssertEqual(try String(contentsOf: fake.opened, encoding: .utf8), "-g /Applications/ymux Dev.app\n", "the bundle path with spaces is one argument")
        XCTAssertTrue(waitFor(2) { self.logText().contains("relaunched (attempt 1)") }, logText())
        XCTAssertTrue(logText().contains("waiting for ymux (pid \(old.processIdentifier)) to quit"))
    }

    func testAnAppThatDoesntQuitIsntOpenedLater() throws {
        let old = try app(), fake = try opener()
        try AppRelauncher.start(pid: old.processIdentifier, log: log, timeout: 1, command: fake.command)
        XCTAssertTrue(waitFor(4) { self.logText().contains("still running after 1s; not relaunching") }, logText())
        old.terminate()
        usleep(600_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fake.opened.path), "the relauncher gave up; a later quit doesn't relaunch")
    }

    func testAFailedOpenIsRetried() throws {
        let old = try app(), fake = try opener(failures: 1)
        try AppRelauncher.start(pid: old.processIdentifier, log: log, timeout: 30, command: fake.command)
        old.terminate()
        XCTAssertTrue(waitFor(8) { FileManager.default.fileExists(atPath: fake.opened.path) }, logText())
        XCTAssertTrue(waitFor(2) { self.logText().contains("relaunched (attempt 2)") }, logText())
        XCTAssertTrue(logText().contains("attempt 1 failed"))
        XCTAssertTrue(logText().contains("fake open failed"), "the opener's own output is logged")
    }

    /// The relauncher mustn't keep what the app had open (its data lock, the phone listener):
    /// only /dev/null on 0, 1 and 2.
    func testTheDetachedProcessInheritsNoDescriptors() throws {
        // A high number: `ls` opens a low one of its own to read /dev/fd.
        let opened = open(root.appendingPathComponent("held").path, O_CREAT | O_RDWR, 0o600)
        let held = dup2(opened, 200); close(opened)
        XCTAssertEqual(held, 200); defer { close(held) }
        let out = root.appendingPathComponent("fds")
        let pid = try AppRelauncher.spawnDetached("/bin/sh", ["-c", "ls /dev/fd > '\(out.path)'"])
        XCTAssertTrue(waitFor(5) { (try? String(contentsOf: out, encoding: .utf8))?.isEmpty == false })
        let fds = Set((try String(contentsOf: out, encoding: .utf8)).split(separator: "\n").map(String.init))
        XCTAssertFalse(fds.contains(String(held)), "inherited \(fds)")
        var status: Int32 = 0; waitpid(pid, &status, 0)
    }

    func testTheOpenCommandAndTheEnvironmentItCarries() {
        let bundle = URL(fileURLWithPath: "/Users/me/Applications/ymux Dev.app")
        XCTAssertEqual(AppRelauncher.openCommand(bundle: bundle, environment: ["YMUX_RESTARTED_BY": "phone", "YMUX_DATA_DIR": "/tmp/d"], background: true),
                       ["/usr/bin/open", "-g", "--env", "YMUX_DATA_DIR=/tmp/d", "--env", "YMUX_RESTARTED_BY=phone", bundle.path])
        XCTAssertEqual(AppRelauncher.openCommand(bundle: bundle, environment: [:], background: false), ["/usr/bin/open", bundle.path])
        XCTAssertEqual(AppRelauncher.carriedEnvironment(["YMUX_DATA_DIR": "/d", "YMUX_RESTARTED_BY": "old", "PATH": "/bin", "CLAUDECODE": "1"], dropping: ["YMUX_RESTARTED_BY"]),
                       ["YMUX_DATA_DIR": "/d"], "only ymux's own settings; not the shell's or Claude Code's")
    }

    func testTheInstalledVersionIsShownOnlyWhenItDiffers() {
        let running = ("0.195.0", "412", "949fef22f05e")
        XCTAssertEqual(InstalledVersion.describe(running: running, installed: running).installed, nil)
        XCTAssertEqual(InstalledVersion.describe(running: running, installed: nil).running, "0.195.0 (build 412)", "no readable bundle: nothing installed to offer")
        let update = InstalledVersion.describe(running: running, installed: ("0.196.0", "413", "abcdef012345"))
        XCTAssertEqual(update.running, "0.195.0 (build 412)"); XCTAssertEqual(update.installed, "0.196.0 (build 413)")
        // Two development builds with one version and build: the commits tell them apart.
        let dev = InstalledVersion.describe(running: ("0.195.0", "199", "949fef22f05e-dirty"), installed: ("0.195.0", "199", "1234567890ab"))
        XCTAssertEqual(dev.running, "0.195.0 (build 199, 949fef2+)"); XCTAssertEqual(dev.installed, "0.195.0 (build 199, 1234567)")
    }

    func testTheLogStaysSmall() throws {
        let line = String(repeating: "x", count: 1000)
        for _ in 0..<300 { RestartLog.append(line, to: log) }
        let size = try FileManager.default.attributesOfItem(atPath: log.path)[.size] as! Int
        XCTAssertLessThanOrEqual(size, RestartLog.limit + 2000)
        RestartLog.append("newest", to: log)
        let text = logText()
        XCTAssertTrue(text.hasSuffix("newest\n")); XCTAssertTrue(text.hasPrefix("20"), "starts at a line")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int, 0o600)
    }
}
#endif
