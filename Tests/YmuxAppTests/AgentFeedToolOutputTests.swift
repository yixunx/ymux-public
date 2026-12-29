import XCTest
import YmuxMac
import YmuxProtocol
@testable import YmuxApp

final class AgentFeedToolOutputTests: XCTestCase {
    func testLocalOutputFileOffersOpenInDefaultEditorAndCopyPath() {
        let item = AgentFeedItem(
            id: "tool:mcp-1",
            kind: .tool,
            text: "call_mcp_tool",
            title: "ymux_read_goal",
            subtitle: "ymux_4efdf013",
            toolStatus: .completed,
            output: "{\"goal\":\"preview\"}",
            outputFile: "/Users/example/.gemini/antigravity-cli/brain/abc/.system_generated/steps/24/output.txt",
            outputTruncated: true,
            outputFileBytes: 49_038
        )

        let p = ToolOutputPresentation(item: item, isRemote: false)
        XCTAssertTrue(p.hasOutput)
        XCTAssertTrue(p.showsFooter)
        XCTAssertEqual(p.primaryAction?.kind, .openLocalFile(item.outputFile!))
        XCTAssertEqual(p.primaryAction?.label, "Open output.txt")
        XCTAssertEqual(p.secondaryAction?.kind, .copyPath(item.outputFile!))
        XCTAssertTrue(p.statusLabel?.contains("Truncated") == true)
        XCTAssertTrue(p.statusLabel?.contains("KB") == true)
        XCTAssertNotNil(p.collapsedBadge)
    }

    func testRemoteOutputFileNeverOffersLocalFileOpen() {
        let item = AgentFeedItem(
            id: "tool:mcp-remote",
            kind: .tool,
            text: "call_mcp_tool",
            title: "ymux_read_goal",
            subtitle: "ymux_4efdf013",
            toolStatus: .completed,
            output: "{\"goal\":\"remote-preview\"}",
            outputFile: "/home/linux/.gemini/antigravity-cli/brain/abc/.system_generated/steps/24/output.txt",
            outputTruncated: true,
            outputFileBytes: 49_038
        )

        // Without VS Code remote configured: copy remote path + open synced preview only.
        let plain = ToolOutputPresentation(item: item, isRemote: true, canOpenRemoteInVSCode: false)
        XCTAssertEqual(plain.primaryAction?.kind, .copyPath(item.outputFile!))
        XCTAssertEqual(plain.secondaryAction?.kind, .openPreviewInEditor)
        XCTAssertTrue(plain.statusLabel?.contains("on host") == true)

        // With VS Code remote configured: open in VS Code + copy path, still never local open.
        let vscode = ToolOutputPresentation(item: item, isRemote: true, canOpenRemoteInVSCode: true)
        XCTAssertEqual(vscode.primaryAction?.kind, .openRemoteVSCode(item.outputFile!))
        XCTAssertEqual(vscode.secondaryAction?.kind, .copyPath(item.outputFile!))
    }

    func testTruncatedInlineOutputWithoutFileOffersOpenFullOutputLocallyAndPreviewRemotely() {
        let preview = String(repeating: "a", count: 12_000)
        let item = AgentFeedItem(
            id: "tool:read-big",
            kind: .tool,
            text: "read_file",
            title: "Read big.txt",
            subtitle: "/tmp/big.txt",
            toolStatus: .completed,
            output: preview,
            outputTruncated: true,
            outputTotalChars: 25_228
        )

        let local = ToolOutputPresentation(item: item, isRemote: false)
        XCTAssertEqual(local.collapsedBadge, "truncated")
        XCTAssertEqual(local.statusLabel, "12,000 / 25,228 chars")
        XCTAssertEqual(local.primaryAction?.kind, .openFullOutput)
        XCTAssertEqual(local.primaryAction?.label, "Open full output")
        XCTAssertEqual(local.secondaryAction?.kind, .copyOutput)

        let remote = ToolOutputPresentation(item: item, isRemote: true)
        XCTAssertEqual(remote.primaryAction?.kind, .openPreviewInEditor)
        XCTAssertEqual(remote.secondaryAction?.kind, .copyOutput)
    }

    func testShortOutputStaysCompactWhileLongUntruncatedOutputOffersEditorShortcut() {
        let short = AgentFeedItem(
            id: "tool:short",
            kind: .tool,
            text: "call_mcp_tool",
            title: "probe_small",
            subtitle: "probe_srv",
            toolStatus: .completed,
            output: "{\"status\":\"ok\"}"
        )
        let shortP = ToolOutputPresentation(item: short, isRemote: false)
        XCTAssertTrue(shortP.hasOutput)
        XCTAssertFalse(shortP.showsFooter)
        XCTAssertNil(shortP.collapsedBadge)

        let medium = AgentFeedItem(
            id: "tool:medium",
            kind: .tool,
            text: "run_command",
            title: "List files",
            toolStatus: .completed,
            output: String(repeating: "line\n", count: 20)
        )
        let mediumP = ToolOutputPresentation(item: medium, isRemote: false)
        XCTAssertTrue(mediumP.showsFooter)
        XCTAssertEqual(mediumP.primaryAction?.kind, .openPreviewInEditor)
        XCTAssertEqual(mediumP.primaryAction?.label, "Open in editor")
    }

    func testLocalFileLinkOpensOutputTextAndLogDirectlyButRevealsRunnableScripts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tool-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let txt = dir.appendingPathComponent("output.txt")
        let log = dir.appendingPathComponent("task-1.log")
        let cmd = dir.appendingPathComponent("run.command")
        try "hello".write(to: txt, atomically: true, encoding: .utf8)
        try "log".write(to: log, atomically: true, encoding: .utf8)
        try "#!/bin/sh\necho hi\n".write(to: cmd, atomically: true, encoding: .utf8)

        XCTAssertEqual(LocalFileLink.action(for: txt), .open(txt.resolvingSymlinksInPath()))
        XCTAssertEqual(LocalFileLink.action(for: log), .open(log.resolvingSymlinksInPath()))
        XCTAssertEqual(LocalFileLink.action(for: cmd), .reveal(cmd.resolvingSymlinksInPath()))
    }
}
