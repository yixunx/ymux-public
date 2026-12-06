#if os(macOS)
import XCTest
import YmuxMac

/// The private socket a remote terminal's `nc -U` connects to (step 6c): output written
/// before and after `nc` connects reaches it in order, and what it reads comes back.
final class RemoteTerminalBridgeTests: XCTestCase {
    final class Received: @unchecked Sendable {
        private let lock = NSLock(); private var data = Data()
        func add(_ more: Data) { lock.withLock { data.append(more) } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }

    func testOutputAndInputPassThroughNC() throws {
        let bridge = try RemoteTerminalBridge()
        defer { bridge.close() }
        XCTAssertLessThan(bridge.path.utf8.count, 104)
        let received = Received()
        bridge.onInput = { received.add($0) }
        bridge.write(Data("before-".utf8))
        let nc = Process(), stdin = Pipe(), stdout = Pipe()
        nc.executableURL = URL(fileURLWithPath: "/usr/bin/nc"); nc.arguments = ["-U", bridge.path]
        nc.standardInput = stdin; nc.standardOutput = stdout
        try nc.run()
        defer { if nc.isRunning { nc.terminate() } }
        let output = Received()
        stdout.fileHandleForReading.readabilityHandler = { handle in output.add(handle.availableData) }
        bridge.write(Data("after".utf8))
        stdin.fileHandleForWriting.write(Data("typed".utf8))
        let deadline = Date().addingTimeInterval(5)
        while (output.text != "before-after" || received.text != "typed"), Date() < deadline { usleep(20_000) }
        XCTAssertEqual(output.text, "before-after")
        XCTAssertEqual(received.text, "typed")
        // One viewer: the name is gone once it connected.
        XCTAssertFalse(FileManager.default.fileExists(atPath: bridge.path))
        stdout.fileHandleForReading.readabilityHandler = nil
    }

    func testLargeOutputArrivesWhole() throws {
        let bridge = try RemoteTerminalBridge()
        defer { bridge.close() }
        let nc = Process(), stdout = Pipe()
        nc.executableURL = URL(fileURLWithPath: "/usr/bin/nc"); nc.arguments = ["-U", bridge.path]
        nc.standardInput = Pipe(); nc.standardOutput = stdout
        try nc.run()
        defer { if nc.isRunning { nc.terminate() } }
        let output = Received()
        stdout.fileHandleForReading.readabilityHandler = { handle in output.add(handle.availableData) }
        let chunk = String(repeating: "0123456789abcdef", count: 4096)  // 64 KB
        for _ in 0..<32 { bridge.write(Data(chunk.utf8)) }
        let deadline = Date().addingTimeInterval(10)
        while output.text.utf8.count < 32 * 65536, Date() < deadline { usleep(20_000) }
        XCTAssertEqual(output.text.utf8.count, 32 * 65536)
        XCTAssertEqual(output.text, String(repeating: chunk, count: 32))
        stdout.fileHandleForReading.readabilityHandler = nil
    }
}
#endif
