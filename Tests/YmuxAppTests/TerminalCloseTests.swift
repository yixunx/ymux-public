import AppKit
import XCTest
@testable import YmuxApp

/// Closing a Ghostty terminal hands its surface to `SurfaceReaper` instead of freeing it on
/// the main thread, which could wait forever on a stalled GPU (#481).
final class TerminalCloseTests: XCTestCase {
    private func processes(_ marker: String) -> [String] {
        let pgrep = Process(); pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep"); pgrep.arguments = ["-f", marker]
        let pipe = Pipe(); pgrep.standardOutput = pipe
        guard (try? pgrep.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); pgrep.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }
    @MainActor private func wait(_ what: String, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), what)
    }
    @MainActor private func terminal(_ marker: String) async throws -> EmbeddedTerminalView {
        _ = NSApplication.shared
        let view = try EmbeddedTerminalView(command: "/bin/sh -c 'sleep 600' \(marker)", cwd: NSTemporaryDirectory())
        await wait("the terminal's process starts") { !processes(marker).isEmpty }
        return view
    }

    @MainActor func testClosingEndsTheProcessAndFreesTheSurfaceLater() async throws {
        let marker = "ymux-close-test-\(UUID().uuidString.prefix(8))"
        let view = try await terminal(marker)
        let freed = SurfaceReaper.shared.freed
        var exits = 0
        view.onExit = { _ in exits += 1 }
        let start = Date()
        view.close()
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.05, "close doesn't wait for Ghostty's threads")
        XCTAssertNil(view.surface)
        XCTAssertTrue(view.ended)
        await wait("the process ends") { processes(marker).isEmpty }
        await wait("the surface is freed") { SurfaceReaper.shared.freed == freed + 1 && SurfaceReaper.shared.pending == 0 }
        view.close()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(SurfaceReaper.shared.freed, freed + 1, "a second close frees nothing")
        XCTAssertEqual(exits, 0, "a closed terminal reports no exit")
    }

    @MainActor func testADroppedTerminalIsFreedToo() async throws {
        let marker = "ymux-close-test-\(UUID().uuidString.prefix(8))"
        var view: EmbeddedTerminalView? = try await terminal(marker)
        let freed = SurfaceReaper.shared.freed
        XCTAssertNotNil(view?.surface)
        view = nil
        await wait("the process ends") { processes(marker).isEmpty }
        await wait("the surface is freed") { SurfaceReaper.shared.freed == freed + 1 && SurfaceReaper.shared.pending == 0 }
    }
}
