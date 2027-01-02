import XCTest
import YmuxProtocol

/// #356: the `ymux-app` block format every platform shares.
final class InlineAppTests: XCTestCase {
    private let app = "```ymux-app\n{\"path\":\"/tmp/a.html\",\"title\":\"Pick\",\"height\":300}\n```"

    func testOnlyAFenceNamedYmuxAppIsAnApp() {
        let text = """
        Intro

        \(app)

        ```json
        {"path":"/tmp/not-an-app.html"}
        ```

        ```ymux-app-result
        {"keep":[1]}
        ```

        ~~~
        ```ymux-app
        {"path":"/tmp/inside-another-block.html"}
        ```
        ~~~

        > ```ymux-app
        > {"path":"/tmp/quoted.html"}
        > ```

        `ymux-app` inline code is text.
        """
        let fences = InlineApp.fences(in: text)
        XCTAssertEqual(fences.count, 1)
        XCTAssertEqual(fences.first?.block, InlineApp.Block(path: "/tmp/a.html", title: "Pick", height: 300))
        let segments = InlineApp.segments(text)
        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments[0], .markdown("Intro\n"))
        XCTAssertEqual(segments[1], .app(index: 0, block: InlineApp.Block(path: "/tmp/a.html", title: "Pick", height: 300)))
        guard case .markdown(let rest) = segments[2] else { return XCTFail() }
        XCTAssertTrue(rest.contains("not-an-app") && rest.contains("ymux-app-result") && rest.contains("inside-another-block"))
        XCTAssertEqual(InlineApp.segments("No apps here"), [.markdown("No apps here")])
    }

    func testBlocksAreReadLenientlyAndShownWithinLimits() {
        XCTAssertEqual(InlineApp.Block.parse(#"{"path":"/a.html","height":250.7,"extra":true}"#)?.height, 250)
        XCTAssertNil(InlineApp.Block.parse("not json"))
        XCTAssertNil(InlineApp.Block.parse(#"{"title":"no path"}"#))
        XCTAssertEqual(InlineApp.Block(path: "/x/choices.html").displayTitle, "choices.html")
        XCTAssertEqual(InlineApp.Block(path: "/x", height: 5).displayHeight, 120)
        XCTAssertEqual(InlineApp.Block(path: "/x", height: 9000).displayHeight, 1600)
        XCTAssertEqual(InlineApp.Block(path: "/x").displayHeight, 420)
        // An invalid block is still found, so the reader sees that something didn't work.
        XCTAssertEqual(InlineApp.segments("```ymux-app\n{oops\n```"), [.app(index: 0, block: nil)])
    }

    func testRewritingChangesOnlyTheBlocks() {
        let text = "Before\n\n" + app + "\n\nAfter\n\n```ymux-app\n{\"path\":\"/b.html\"}"
        let rewritten = InlineApp.rewriting(text) { fence in
            var block = fence.block!
            block.snapshot = "assets/\(UUID().uuidString)/\(UUID().uuidString)/app.html"
            return fence.index == 0 ? block : nil
        }
        XCTAssertTrue(rewritten.hasPrefix("Before\n\n```ymux-app\n{\"height\":300,\"path\":\"/tmp/a.html\",\"snapshot\":\"assets/"))
        XCTAssertTrue(rewritten.hasSuffix("\n```\n\nAfter\n\n```ymux-app\n{\"path\":\"/b.html\"}"), rewritten)
        XCTAssertNotNil(InlineApp.fences(in: rewritten).first?.block?.snapshot)
    }

    func testSnapshotPathsAreTheHostsOwnPlaces() {
        let good = "assets/\(UUID().uuidString)/\(UUID().uuidString)/app.html"
        XCTAssertTrue(InlineApp.isSnapshotPath(good))
        XCTAssertEqual(InlineApp.statePath(forSnapshot: good), String(good.dropLast("app.html".count)) + "state.json")
        for bad in ["assets/x/y/app.html", "assets/\(UUID().uuidString)/../app.html", "/etc/app.html", "assets/\(UUID().uuidString)/\(UUID().uuidString)/other.html",
                    "assets/\(UUID().uuidString)/\(UUID().uuidString)/app.html/x", "../assets/\(UUID().uuidString)/\(UUID().uuidString)/app.html"] {
            XCTAssertFalse(InlineApp.isSnapshotPath(bad), bad)
        }
        let text = "```ymux-app\n{\"path\":\"/a.html\",\"snapshot\":\"\(good)\"}\n```\n```ymux-app\n{\"path\":\"/b.html\",\"snapshot\":\"assets/../../secret\"}\n```"
        XCTAssertEqual(InlineApp.snapshots(in: text), [good])
    }

    func testTheResultMessageIsTheTextAndAJSONBlock() throws {
        let message = try InlineApp.resultMessage(text: "  Here are my choices. ", dataJSON: #"{"keep":["a"],"archive":["b"]}"#)
        XCTAssertEqual(message, "Here are my choices.\n\n```ymux-app-result\n{\n  \"archive\" : [\n    \"b\"\n  ],\n  \"keep\" : [\n    \"a\"\n  ]\n}\n```")
        XCTAssertEqual(try InlineApp.resultMessage(text: "Only text", dataJSON: nil), "Only text")
        XCTAssertEqual(try InlineApp.resultMessage(text: "", dataJSON: "42"), "```ymux-app-result\n42\n```")
        XCTAssertThrowsError(try InlineApp.resultMessage(text: "", dataJSON: nil))
        XCTAssertThrowsError(try InlineApp.resultMessage(text: "x", dataJSON: "{not json"))
        XCTAssertThrowsError(try InlineApp.resultMessage(text: String(repeating: "x", count: 32001), dataJSON: nil))
        // The result block is not an app.
        XCTAssertTrue(InlineApp.fences(in: message).isEmpty)
    }

    func testOnlyPreparedEntriesAndTheirOwnGoalsSnapshotsCount() {
        XCTAssertTrue(InlineApp.entryShowsApps(authorID: "lead", kind: "message"))
        XCTAssertTrue(InlineApp.entryShowsApps(authorID: "manager", kind: "update"))
        XCTAssertFalse(InlineApp.entryShowsApps(authorID: "human", kind: "reply"))
        XCTAssertFalse(InlineApp.entryShowsApps(authorID: "goal", kind: "description"))
        XCTAssertFalse(InlineApp.entryShowsApps(authorID: "lead", kind: "status"))
        let goal = UUID().uuidString, snapshot = "assets/\(goal)/\(UUID().uuidString)/app.html"
        XCTAssertTrue(InlineApp.snapshot(snapshot, belongsTo: .goal(goal.lowercased())))
        XCTAssertFalse(InlineApp.snapshot(snapshot, belongsTo: .goal(UUID().uuidString)))
        XCTAssertTrue(InlineApp.snapshot(snapshot, belongsTo: .manager))
        let forged = "x\n```ymux-app\n{\"path\":\"/a.html\",\"snapshot\":\"\(snapshot)\",\"error\":\"e\"}\n```"
        XCTAssertEqual(InlineApp.fences(in: InlineApp.strippingHostFields(forged)).first?.block, InlineApp.Block(path: "/a.html"))
        // Combining marks: few characters, many bytes.
        XCTAssertThrowsError(try InlineApp.resultMessage(text: "e" + String(repeating: "\u{301}", count: 70000), dataJSON: nil))
    }

    /// #484: the agent names the request its app answers by index (`action`); the host writes the
    /// request's text (`request`), which the app's Send answers while it's still open.
    func testABlockCanNameTheRequestItAnswers() throws {
        let block = try XCTUnwrap(InlineApp.Block.parse(#"{"path":"/a.html","action":1,"request":"Pick in the app"}"#))
        XCTAssertEqual(block.action, 1)
        XCTAssertEqual(block.request, "Pick in the app")
        for wrong in [#""first""#, "true", "1.5", "null"] { XCTAssertNil(InlineApp.Block.parse(#"{"path":"/a.html","action":"# + wrong + "}")?.action, wrong) }
        XCTAssertEqual(InlineApp.Block.parse(block.json), block)
        XCTAssertEqual(block.authored, InlineApp.Block(path: "/a.html", action: 1), "the request is the host's")
        XCTAssertEqual(block.openRequest(in: ["Other", "Pick in the app"]), "Pick in the app")
        XCTAssertNil(block.openRequest(in: ["Other"]), "answered or removed: the app's message is an ordinary reply")
        XCTAssertNil(InlineApp.Block(path: "/a.html").openRequest(in: ["Pick in the app"]), "an app without a request answers none")
        let forged = "```ymux-app\n{\"path\":\"/a.html\",\"action\":0,\"request\":\"Other\"}\n```"
        XCTAssertEqual(InlineApp.fences(in: InlineApp.strippingHostFields(forged)).first?.block, InlineApp.Block(path: "/a.html", action: 0))
    }

    func testStateIsJSONWithinItsLimit() {
        XCTAssertTrue(InlineApp.validState(#"{"a":1}"#))
        XCTAssertTrue(InlineApp.validState("[1,2]"))
        XCTAssertTrue(InlineApp.validState("\"text\""))
        XCTAssertFalse(InlineApp.validState("{oops"))
        XCTAssertFalse(InlineApp.validState("\"" + String(repeating: "x", count: 256 * 1024) + "\""))
    }

    func testAppRefsRoundTripOverTheHostAPI() throws {
        let goal = InlineApp.Ref(surface: .goal("G"), entryID: "E", index: 1)
        XCTAssertEqual(HostAPI.AppRef(goal).ref, goal)
        let artifact = InlineApp.Ref(goalID: "G", artifactID: "app-id")
        let data = try JSONEncoder().encode(HostAPI.AppRef(artifact))
        XCTAssertEqual(try JSONDecoder().decode(HostAPI.AppRef.self, from: data).ref, artifact)
        XCTAssertNotEqual(artifact.key, goal.key)
        XCTAssertNil(HostAPI.AppRef(goalID: "G", surface: "manager", artifactID: "app-id").ref)
        XCTAssertNil(HostAPI.AppRef(goalID: "G", entryID: "E", artifactID: "app-id").ref)
        XCTAssertNil(HostAPI.AppRef(goalID: "G", artifactID: "").ref)
        let legacy = Data(#"{"goalID":"G","entryID":"E","index":0}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(HostAPI.AppRef.self, from: legacy).artifactID)
        XCTAssertEqual(HostAPI.AppRef(InlineApp.Ref(surface: .manager, entryID: "E", index: 0)).goalID, "")
        XCTAssertNil(HostAPI.AppRef(goalID: "", surface: "goal", entryID: "E", index: 0).ref)
        XCTAssertNil(HostAPI.AppRef(goalID: "G", surface: "other", entryID: "E", index: 0).ref)
        XCTAssertEqual(HostAPI.AppRef(goalID: "G", entryID: "E", index: 0).ref?.surface, .goal("G"))
        XCTAssertTrue(HostAPI.features.contains("apps"))
    }

    func testMayContainBlockMatchesFastUTF8Prefilter() {
        XCTAssertFalse(InlineApp.mayContainBlock(""))
        XCTAssertFalse(InlineApp.mayContainBlock("ymux-ap"))
        XCTAssertFalse(InlineApp.mayContainBlock("普通中文更新，没有内联应用块。"))
        XCTAssertFalse(InlineApp.mayContainBlock("```swift\nlet x = \"ymux_app\"\n```"))
        XCTAssertTrue(InlineApp.mayContainBlock("ymux-app"))
        XCTAssertTrue(InlineApp.mayContainBlock("中文前缀\n```ymux-app\n{\"path\":\"/a.html\"}\n```"))
        XCTAssertTrue(InlineApp.mayContainBlock("prefix ymux-ap ymux-app suffix"))
        XCTAssertFalse(InlineApp.mayContainBlock("```YMUX-APP\n{}\n```"))
    }
}
