import Foundation
import XCTest
@testable import YmuxCore

final class CodexClientIdentityTests: XCTestCase {
    func testCustomNamesAreTrimmedAndAreSafeAsHTTPProductTokens() {
        XCTAssertEqual(CodexClientIdentity.validCustomName("  company_dev-2.1\n"), "company_dev-2.1")
        for name in ["", "a b", "a\r\nb", "a/b", "工具", "codex-backend", "codex_app_server_daemon", "codex-tui", String(repeating: "a", count: 65)] {
            XCTAssertNil(CodexClientIdentity.validCustomName(name), name.debugDescription)
        }
    }

    @MainActor func testSavedSettingsReachInitializeWithTheRunningYmuxVersion() async throws {
        let cases: [(CodexClientIdentity?, String)] = [
            (nil, "codex_cli_rs"),
            (.codexDefault, "codex_cli_rs"),
            (.ymux, "ymux"),
            (.custom("  example-client "), "example-client"),
            (.custom("codex-tui"), "codex_cli_rs"),
        ]
        for (identity, name) in cases {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let record = HostRecord(endpoint: "ws://127.0.0.1:1", pid: ProcessInfo.processInfo.processIdentifier,
                                    executable: "/unused", version: "codex-cli 0.173.0", instanceID: "fixture")
            do {
                let model = try Coordinator(directory: dir)
                model.state.settings.codexClientIdentity = identity
                model.state.settings.claudeExecutable = "/unused"
                model.state.settings.piExecutable = "/unused"
                try model.persist("fixture")
                try JSONEncoder().encode(record).write(to: dir.appendingPathComponent("host.json"))
            }

            let model = try Coordinator(directory: dir, ymuxVersion: "0.292.0")
            XCTAssertEqual(model.state.settings.codexClientIdentity, identity)
            model.client.openSocket = { _ in
                IdentitySocket(userAgent: "\(name)/0.173.0 (macOS; arm64) terminal (\(name); 0.292.0)", originator: name)
            }
            try await model.connect()
            defer { model.client.disconnect() }
            let info = object(model.client.initializeResult["clientInfo"])
            XCTAssertEqual(info["name"] as? String, name)
            XCTAssertEqual(info["version"] as? String, "0.292.0")
            XCTAssertEqual(object(model.client.initializeResult["capabilities"])["experimentalApi"] as? Bool, true)
            XCTAssertFalse(model.codexClientIdentityNeedsRestart)
            model.state.settings.codexClientIdentity = identity == .ymux ? .codexDefault : .ymux
            XCTAssertTrue(model.codexClientIdentityNeedsRestart)
        }
    }

    @MainActor func testNewThreadOriginatorMismatchIsLoggedOnceAndResumeIsAllowed() async throws {
        let client = RPCClient()
        var warnings: [String] = []
        client.logIdentityMismatch = { warnings.append($0) }
        client.openSocket = { _ in IdentitySocket(userAgent: "codex_cli_rs/0.173.0 (macOS; arm64) terminal", originator: "ymux") }
        try await client.connect(endpoint: "ws://127.0.0.1:1", token: "fixture")
        defer { client.disconnect() }

        let resumed = try await client.call("thread/resume")
        XCTAssertEqual(object(resumed["thread"])["originator"] as? String, "ymux")
        XCTAssertTrue(warnings.isEmpty)
        for _ in 0..<2 {
            let started = try await client.call("thread/start")
            XCTAssertEqual(object(started["thread"])["originator"] as? String, "ymux")
        }
        XCTAssertTrue(client.identityMismatch)
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings.first?.contains("thread/start originator") == true)
    }

    @MainActor func testInitializeDetectsAnOlderHostStillUsingYmuxAsTheProduct() async throws {
        let client = RPCClient()
        var warnings: [String] = []
        client.logIdentityMismatch = { warnings.append($0) }
        client.openSocket = { _ in IdentitySocket(userAgent: "ymux/0.173.0 (macOS; arm64) terminal (ymux; 0.1.0)", originator: "ymux") }
        try await client.connect(endpoint: "ws://127.0.0.1:1", token: "fixture")
        defer { client.disconnect() }
        XCTAssertTrue(client.connected)
        XCTAssertTrue(client.identityMismatch)
        XCTAssertTrue(warnings.first?.contains("initialize User-Agent") == true)
    }
}

private final class IdentitySocket: RPCSocket {
    private let replies = AsyncStream<Data>.makeStream()
    private let userAgent: String
    private let originator: String

    init(userAgent: String, originator: String) {
        self.userAgent = userAgent
        self.originator = originator
    }

    func send(_ text: String) async throws {
        let request = object(try JSONSerialization.jsonObject(with: Data(text.utf8)))
        guard let id = request["id"] as? Int else { return }
        var result: Object = [:]
        switch string(request["method"]) {
        case "initialize":
            result = object(request["params"])
            result["userAgent"] = userAgent
        case "thread/start", "thread/resume":
            result["thread"] = ["id": "fixture", "originator": originator]
        case "model/list":
            result["data"] = [Object]()
        default: break
        }
        replies.continuation.yield(Data(jsonText(["id": id, "result": result]).utf8))
    }

    func receive() async throws -> Data {
        var iterator = replies.stream.makeAsyncIterator()
        guard let data = await iterator.next() else { throw YmuxError.message("Fixture closed") }
        return data
    }

    func close() { replies.continuation.finish() }
}
