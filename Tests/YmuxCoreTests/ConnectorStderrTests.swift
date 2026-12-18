import XCTest
@testable import YmuxCore

/// A remote host's connect command: its stderr reader stops at end of file instead of
/// being called again at once forever, which spun a core while the main thread hung (#481).
/// On macOS and Linux.
final class ConnectorStderrTests: XCTestCase {
    private final class Count: @unchecked Sendable {
        private let lock = NSLock(); private var value = 0
        func add() { lock.withLock { value += 1 } }
        var now: Int { lock.withLock { value } }
    }

    func testTheStderrReaderRemovesItselfAtEndOfFile() throws {
        let pipe = Pipe(), tail = ErrorTail(), calls = Count(), read = tail.reader
        pipe.fileHandleForReading.readabilityHandler = { handle in calls.add(); read(handle) }
        pipe.fileHandleForWriting.write(Data("connect: host unreachable\n".utf8))
        try pipe.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(5)
        while pipe.fileHandleForReading.readabilityHandler != nil, Date() < deadline { usleep(10_000) }
        XCTAssertNil(pipe.fileHandleForReading.readabilityHandler, "the reader is still installed after end of file")
        let settled = calls.now
        usleep(300_000)
        XCTAssertEqual(calls.now, settled, "the reader was called again after end of file")
        XCTAssertLessThan(settled, 10)
        XCTAssertEqual(tail.text, "connect: host unreachable\n")
    }

    func testAConnectorKeepsWhatItsCommandWroteToStderrAfterClosingIt() throws {
        let link = try RemoteHost.processConnector(shell: "/bin/sh")("echo 'no route to host' >&2; exec 2>&-; sleep 2")
        defer { link.stop() }
        let deadline = Date().addingTimeInterval(5)
        while !link.diagnostics().contains("no route to host"), Date() < deadline { usleep(20_000) }
        XCTAssertEqual(link.diagnostics(), "no route to host\n")
    }
}
