#if os(macOS)  // libproc and app bundles: YmuxMac
import XCTest
@testable import YmuxCore
import YmuxMac

final class ReplacedBundlesTests: XCTestCase {
    func testThisProcessIsRunning() throws {
        let path = try XCTUnwrap(ReplacedBundles.executablePath(getpid()))
        XCTAssertTrue(ReplacedBundles.runningExecutables().contains(path))
    }

    func testPruneKeepsOnlyBundlesWithRunningProcesses() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["build1-a", "build2-b"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("\(name)/ymux.app/Contents/MacOS"), withIntermediateDirectories: true)
        }
        try Data().write(to: root.appendingPathComponent("stray-file"))
        let running = root.appendingPathComponent("build2-b/ymux.app/Contents/MacOS/ymux").path
        // A sibling whose name shares the prefix must not keep build2-b's neighbour alive.
        let removed = ReplacedBundles.prune(root, executables: [running, root.path + "/build1-a-other/ymux"])
        XCTAssertEqual(removed.map(\.lastPathComponent), ["build1-a"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["build2-b", "stray-file"])
        XCTAssertEqual(ReplacedBundles.prune(root, executables: []), [], "A failed process lookup deletes nothing")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("build2-b").path))
    }
}
#endif
