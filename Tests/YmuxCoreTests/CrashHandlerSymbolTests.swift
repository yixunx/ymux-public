import XCTest

/// #196: libghostty's Breakpad handler receives the Mach exceptions of every
/// process ymux starts (they inherit its exception port), and answers a foreign
/// task's exception through `catch_exception_raise`, which `exc_server` finds
/// with dlsym. When the ymux binary lacks it, the handler calls exit(1): a
/// crashing test or probe under a Codex worker quit ymux silently. Package.swift
/// keeps the symbol (`-u`), which also fails the link if GhosttyKit stops
/// providing it; this checks the binary this build produced exports it.
final class CrashHandlerSymbolTests: XCTestCase {
    func testTheAppExportsBreakpadsExceptionCallback() throws {
        try skipOnLinux(.appBinary)
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let app = products.appendingPathComponent("ymux")
        guard FileManager.default.isExecutableFile(atPath: app.path) else {
            return XCTFail("\(app.path) wasn't built; run swift build (or the whole swift test) first")
        }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["nm", "-m", "-g", "-U", app.path]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let line = text.split(separator: "\n").first { $0.hasSuffix(" _catch_exception_raise") }
        XCTAssertNotNil(line, "ymux must define and export _catch_exception_raise")
        XCTAssertTrue(line?.contains("(__TEXT,__text) external") == true, String(line ?? ""))
    }
}
