import Foundation
import XCTest
@testable import YmuxCore

final class VSCodeRemoteLocationTests: XCTestCase {
    func testInfersLiteralSSHConnectCommands() {
        let cases: [(String, VSCodeRemoteLocation)] = [
            ("  ssh example '~/.local/bin/ymuxd' connect\n", .ssh(host: "example")),
            (#"ssh "test-host" "/opt/ymux dir/ymuxd" 'connect'"#, .ssh(host: "test-host")),
            (#"ssh -- 'name@server' "'~/.local/bin/ymuxd' connect""#, .ssh(host: "server", user: "name")),
            ("ssh -p 2222 'name@server' ymuxd connect", .ssh(host: "server", user: "name", port: 2222)),
            ("ssh -p2222 work ymuxd connect", .ssh(host: "work", port: 2222)),
            ("ssh 'name@server:2222' ymuxd connect", .ssh(host: "server", user: "name", port: 2222)),
            ("ssh ssh://name@server:2222 ymuxd connect", .ssh(host: "server", user: "name", port: 2222)),
        ]
        for (command, expected) in cases {
            XCTAssertEqual(VSCodeRemoteLocation.infer(command), expected, command)
        }
    }

    func testInfersCoderAliasWithOrWithoutWorkspaceOwner() {
        XCTAssertEqual(VSCodeRemoteLocation.infer("coder ssh ws -- '~/.local/bin/ymuxd' connect"), .ssh(host: "coder.ws"))
        XCTAssertEqual(VSCodeRemoteLocation.infer("coder ssh 'alice/ws' -- ymuxd connect"), .ssh(host: "coder.alice--ws"))
        XCTAssertEqual(VSCodeRemoteLocation.infer("coder ssh alice/ws.agent -- ymuxd connect"), .ssh(host: "coder.alice--ws.agent"))
    }

    func testComplexAndMalformedCommandsNeedAnOverride() {
        for command in [
            "kubectl exec ws -- ymuxd connect", "/bin/ssh x ymuxd connect",
            "ssh -F /tmp/config box ymuxd connect", "ssh -p 65536 box ymuxd connect",
            "ssh -p 2222 box:3333 ymuxd connect", "ssh $(hostname) ymuxd connect",
            #"ssh "$HOST" ymuxd connect"#, "ssh 'box ymuxd connect", "ssh box ymuxd connect && true",
            "ssh box ymuxd connect\nssh elsewhere ymuxd connect", "ssh box not-ymuxd connect",
            "coder ssh --tty ws -- ymuxd connect",
            "coder ssh <workspace> -- ymuxd connect", "coder ssh a/b/c -- ymuxd connect",
        ] {
            XCTAssertNil(VSCodeRemoteLocation.infer(command), command)
        }
    }

    func testRemoteURLsEncodePathAndSelectFileOrFolder() throws {
        let location = VSCodeRemoteLocation.ssh(host: "fixture")
        let path = "/work/目录 test/README #1?%.md"
        let url = try XCTUnwrap(location.url(for: path, line: 28))
        XCTAssertEqual(url.absoluteString, "vscode://vscode-remote/ssh-remote+fixture/work/%E7%9B%AE%E5%BD%95%20test/README%20%231%3F%25.md:28")
        XCTAssertNil(url.query)
        XCTAssertNil(url.fragment)
        XCTAssertEqual(location.url(for: "/repo/Dockerfile")?.absoluteString, "vscode://vscode-remote/ssh-remote+fixture/repo/Dockerfile:1")
        XCTAssertEqual(location.url(for: "/repo.with.dots", directory: true)?.absoluteString, "vscode://vscode-remote/ssh-remote+fixture/repo.with.dots/")
        XCTAssertNil(location.url(for: "repo/file"))
        XCTAssertNil(location.url(for: "/repo/../another"))
    }

    func testRemoteSSHUsesVSCodeEncodingForUserAndPort() throws {
        let location = try XCTUnwrap(VSCodeRemoteLocation.infer("ssh -p 2222 name@server ymuxd connect"))
        let url = try XCTUnwrap(location.url(for: "/repo", directory: true))
        let authority = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.path.split(separator: "/").first)
        XCTAssertEqual(authority, "ssh-remote+7b22686f73744e616d65223a22736572766572222c22706f7274223a323232322c2275736572223a226e616d65227d")
    }

    func testPerHostAliasAndURLTemplateOverrideInference() throws {
        var host = RemoteHostConfig(id: "one", name: "Fixture", command: "ssh original ymuxd connect", vsCodeRemote: "  coder.myws  ")
        XCTAssertEqual(VSCodeRemoteLocation(host: host), .ssh(host: "coder.myws"))
        host.vsCodeRemote = " "
        XCTAssertEqual(VSCodeRemoteLocation(host: host), .ssh(host: "original"))
        host.command = "some-runner"
        host.vsCodeRemote = "vscode://vscode-remote/ssh-remote+override{path}"
        XCTAssertEqual(VSCodeRemoteLocation(host: host)?.url(for: "/b/c d", line: 4)?.absoluteString,
                       "vscode://vscode-remote/ssh-remote+override/b/c%20d:4")

        host.vsCodeRemote = "vscode://coder.coder-remote/open?workspace=ws&folder={path}&owner=alice"
        let url = try XCTUnwrap(VSCodeRemoteLocation(host: host)?.url(for: "/work/目录 %&#?", directory: true))
        XCTAssertTrue(url.absoluteString.contains("folder=%2Fwork%2F%E7%9B%AE%E5%BD%95%20%25%26%23%3F"))
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first(where: { $0.name == "folder" })?.value, "/work/目录 %&#?")
        XCTAssertEqual(query?.first(where: { $0.name == "owner" })?.value, "alice")

        for override in ["vscode://", "vscode://{path}/open", "https://example.com/{path}", "vscode://example.com/no-placeholder"] {
            host.command = "ssh original ymuxd connect"
            host.vsCodeRemote = override
            XCTAssertNil(VSCodeRemoteLocation(host: host), override)
        }
    }

    func testExistingHostSettingsDecodeAndOverridesRoundTrip() throws {
        let json = Data(#"{"id":"one","name":"Existing","command":"ssh box ymuxd connect"}"#.utf8)
        var host = try JSONDecoder().decode(RemoteHostConfig.self, from: json)
        XCTAssertNil(host.vsCodeRemote)
        host.vsCodeRemote = "vscode://vscode-remote/ssh-remote+other{path}"
        XCTAssertEqual(try JSONDecoder().decode(RemoteHostConfig.self, from: JSONEncoder().encode(host)), host)
    }
}
