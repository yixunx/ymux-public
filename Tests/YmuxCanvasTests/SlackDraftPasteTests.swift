import AppKit
import XCTest
@testable import YmuxCanvas

@MainActor final class SlackDraftPasteTests: XCTestCase {
    func testSlackComposerSampleThroughPasteboard() {
        let plain = """
        The integration has a limit. #demo-channel has context.
        See https://example.com/pull/42 for details.
        Try the example input instead.
        """
        let delta = #"""
        {"ops":[
          {"insert":"The "},
          {"attributes":{"link":"https://example.com/docs/integration"},"insert":"integration"},
          {"insert":" has a limit. "},
          {"attributes":{"slackmention":{"id":"C0000000001","label":"#demo-channel","mention":false,"unverified":false}},"insert":"#demo-channel"},
          {"insert":" has context."},
          {"attributes":{"list":"ordered"},"insert":"\n"},
          {"insert":"See "},
          {"attributes":{"link":"https://example.com/pull/42"},"insert":"https://example.com/pull/42"},
          {"insert":" for details."},
          {"attributes":{"list":"ordered"},"insert":"\n"},
          {"insert":"Try the example input instead."},
          {"attributes":{"list":"ordered"},"insert":"\n"}
        ]}
        """#
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString(plain, forType: .string)
        item.setData(pickle([("public.utf8-plain-text", plain), ("slack/texty", delta)]),
                     forType: .init("org.chromium.web-custom-data"))
        board.writeObjects([item])
        XCTAssertNil(board.availableType(from: [.html]))
        XCTAssertEqual(PastedLinks.markdown(from: board), """
            1. The [integration](https://example.com/docs/integration) has a limit. #demo-channel has context.
            2. See https://example.com/pull/42 for details.
            3. Try the example input instead.
            """)
    }

    func testHTMLHasPriorityEvenWithoutAnyHTMLLinks() {
        let plain = "open"
        let data = pickle([("slack/texty", #"{"ops":[{"insert":"open","attributes":{"link":"https://example.com/slack"}}]}"#)])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func put(_ html: String) {
            let item = NSPasteboardItem()
            item.setData(data, forType: .init("org.chromium.web-custom-data"))
            item.setString(plain, forType: .string)
            item.setString(html, forType: .html)
            board.clearContents()
            board.writeObjects([item])
        }
        put("<a href='https://example.com/html'>open</a>")
        XCTAssertEqual(PastedLinks.markdown(from: board), "[open](https://example.com/html)")
        put("<b>open</b>")
        XCTAssertNil(PastedLinks.markdown(from: board))
    }

    func testRepeatedLabelsAndAdjacentFormattedRuns() {
        let delta = #"""
        {"ops":[{"insert":"open; "},
          {"insert":"op","attributes":{"link":"https://example.com/one"}},
          {"insert":"en","attributes":{"bold":true,"link":"https://example.com/one"}},
          {"insert":" and "},
          {"insert":"open","attributes":{"link":"https://example.com/two"}}]}
        """#
        XCTAssertEqual(convert(delta, "open; open and open"),
                       "open; [open](https://example.com/one) and [open](https://example.com/two)")
    }

    func testWhitespaceAloneDoesNotJoinSeparateLinks() {
        let delta = #"""
        {"ops":[{"insert":"A","attributes":{"link":"https://example.com/a"}},
          {"insert":" ","attributes":{"link":"https://example.com/b"}},
          {"insert":"B","attributes":{"link":"https://example.com/b"}},
          {"insert":" "},
          {"insert":" ","attributes":{"link":"https://example.com/b"}},
          {"insert":"C","attributes":{"link":"https://example.com/b"}}]}
        """#
        XCTAssertEqual(convert(delta, "A B  C"),
                       "[A](https://example.com/a) [B](https://example.com/b)  [C](https://example.com/b)")
    }

    func testURLEscapingMatchesHTMLAndBareLinksStayBare() {
        let delta = #"""
        {"ops":[{"insert":"https://example.com","attributes":{"link":"https://example.com"}},
          {"insert":" "},{"insert":"example.com","attributes":{"link":"https://example.com"}},
          {"insert":" "},{"insert":"[notes] 🎉","attributes":{"link":"https://example.com/a(b) c"}}]}
        """#
        XCTAssertEqual(convert(delta, "https://example.com example.com [notes] 🎉"),
                       "https://example.com example.com [&#91;notes&#93; 🎉](https://example.com/a%28b%29%20c)")
    }

    func testMentionsAndOpaqueEmbedsUsePlainText() {
        let delta = #"""
        {"ops":[
          {"insert":"#demo","attributes":{"slackmention":{"id":"C0000000002","label":"#demo"},"link":"https://example.com/profile"}},
          {"insert":" "},{"insert":{"slackmention":{"label":"@Demo","id":"U0000000002"}}},
          {"insert":" "},{"insert":{"emoji":{"name":"party"}}},
          {"insert":" See "},{"insert":"notes","attributes":{"link":"https://example.com"}},
          {"insert":{"image":"https://example.com/image.png"}}]}
        """#
        XCTAssertEqual(convert(delta, "#demo @Demo 🎉\tSee notes [image]"),
                       "#demo @Demo 🎉\tSee [notes](https://example.com) [image]")
        XCTAssertEqual(convert(delta, "#demo @Demo 🎉 See notes"), "#demo @Demo 🎉 See [notes](https://example.com)")
    }

    func testEmbedAlignmentRequiresUnambiguousContext() {
        let delta = #"""
        {"ops":[{"insert":{"emoji":"party"}},{"insert":"same","attributes":{"link":"https://example.com"}},{"insert":{"image":"https://example.com/image.png"}}]}
        """#
        XCTAssertNil(convert(delta, "same same"))
        XCTAssertNil(convert(delta, "different"))
        XCTAssertEqual(convert(delta, "🎉 same image"), "🎉 [same](https://example.com) image")
    }

    func testNestedAndMixedListsRestartAtTheRightLevel() {
        let delta = #"""
        {"ops":[
          {"insert":"Top"},{"insert":"\n","attributes":{"list":"ordered"}},
          {"insert":"Child A"},{"insert":"\n","attributes":{"list":"ordered","indent":1}},
          {"insert":"Leaf"},{"insert":"\n","attributes":{"list":"bullet","indent":2}},
          {"insert":"Child B"},{"insert":"\n","attributes":{"list":"ordered","indent":1}},
          {"insert":"Child bullet"},{"insert":"\n","attributes":{"list":"bullet","indent":1}},
          {"insert":"Child restarted"},{"insert":"\n","attributes":{"list":"ordered","indent":1}},
          {"insert":"Next top"},{"insert":"\n","attributes":{"list":"ordered"}},
          {"insert":"Next child"},{"insert":"\n","attributes":{"list":"ordered","indent":1}},
          {"insert":"Break\n","attributes":{"blockquote":true}},
          {"insert":"New list"},{"insert":"\n","attributes":{"list":"ordered"}}]}
        """#
        let plain = "Top\nChild A\nLeaf\nChild B\nChild bullet\nChild restarted\nNext top\nNext child\nBreak\nNew list"
        XCTAssertEqual(convert(delta, plain),
                       "1. Top\n    1. Child A\n        - Leaf\n    2. Child B\n    - Child bullet\n    1. Child restarted\n2. Next top\n    1. Next child\nBreak\n1. New list")
    }

    func testListOnlyKeepsExistingMarkersAndRawSpacing() {
        let delta = #"""
        {"ops":[{"insert":"First item"},{"insert":"\n","attributes":{"list":"ordered"}},
                {"insert":"Second item"},{"insert":"\n","attributes":{"list":"ordered"}},
                {"insert":"Bullet"},{"insert":"\n","attributes":{"list":"bullet"}}]}
        """#
        XCTAssertEqual(convert(delta, "1.\tFirst\u{00a0}item\r\nSecond item\r\n\t•\tBullet\r\n"),
                       "1.\tFirst\u{00a0}item\r\n2. Second item\r\n\t•\tBullet\r\n")
        XCTAssertNil(convert(delta, "1. First item\n2. Second item\n- Bullet"))
    }

    func testExistingMarkersDoNotBecomePartOfLink() {
        let delta = #"""
        {"ops":[{"insert":"Top"},{"insert":"\n","attributes":{"list":"ordered"}},
          {"insert":"linked","attributes":{"link":"https://example.com"}},
          {"insert":"\n","attributes":{"list":"bullet","indent":1}}]}
        """#
        XCTAssertEqual(convert(delta, "1. Top\n-\tlinked"), "1. Top\n    -\t[linked](https://example.com)")
        XCTAssertEqual(convert(delta, "1. Top\n\t- linked"), "1. Top\n\t- [linked](https://example.com)")
        let depthTwo = delta.replacingOccurrences(of: #""indent":1"#, with: #""indent":2"#)
        XCTAssertEqual(convert(depthTwo, "1. Top\n \t  - linked"), "1. Top\n \t    - [linked](https://example.com)")
    }

    func testOtherFormattingAndMismatchedTextFallBackToPlain() {
        XCTAssertNil(convert(#"{"ops":[{"insert":"text","attributes":{"bold":true,"code-block":true}}]}"#, "text"))
        XCTAssertNil(convert(#"{"ops":[{"insert":"text","attributes":{"link":"https://example.com"}}]}"#, "text text"))
        XCTAssertNil(convert(#"{"ops":[{"insert":"text","attributes":{"link":"https://example.com"}},{"insert":"\n","attributes":{"list":"ordered"}},{"insert":"rest"}]}"#, "text\nwrong"))
    }

    func testMalformedPicklesAndJSONAreRejected() {
        let delta = #"{"ops":[{"insert":"test","attributes":{"link":"https://example.com"}}]}"#
        let good = pickle([("slack/texty", delta)])
        XCTAssertEqual(SlackDraftPaste.markdown(customData: good, plain: "test"), "[test](https://example.com)")
        let withOthers = pickle([("example/first", "a"), ("public.utf8-plain-text", "test"), ("slack/texty", delta), ("example/last", "")])
        XCTAssertEqual(SlackDraftPaste.markdown(customData: withOthers, plain: "test"), "[test](https://example.com)")
        var excessiveLength = good
        excessiveLength.replaceSubrange(8..<12, with: word(Int(UInt32.max)))
        var excessiveCount = good
        excessiveCount.replaceSubrange(4..<8, with: word(Int(UInt32.max)))
        var badPadding = good
        badPadding[34] = 1  // slack/texty has eleven UTF-16 code units.
        var trailing = good + Data([0, 0, 0, 0])
        trailing.replaceSubrange(0..<4, with: word(trailing.count - 4))
        for bytes in [Data(), Data(good.dropLast()), Data(good.dropLast(4)), excessiveLength, excessiveCount, badPadding, trailing,
                      pickle([("example/plain", delta)]),
                      pickle([("slack/texty", delta), ("slack/texty", delta)]),
                      pickle([("slack/texty", "{invalid")]), pickle([("slack/texty", #"{"ops":[{"retain":1}]}"#)])] {
            XCTAssertNil(SlackDraftPaste.markdown(customData: bytes, plain: "test"))
        }
    }

    private func convert(_ delta: String, _ plain: String) -> String? {
        SlackDraftPaste.markdown(customData: pickle([("slack/texty", delta)]), plain: plain)
    }

    private func pickle(_ entries: [(String, String)]) -> Data {
        var payload = word(entries.count)
        for (type, value) in entries {
            for field in [type, value] {
                let bytes = field.data(using: .utf16LittleEndian)!
                payload.append(word(bytes.count / 2))
                payload.append(bytes)
                payload.append(Data(repeating: 0, count: (4 - bytes.count % 4) % 4))
            }
        }
        return word(payload.count) + payload
    }

    private func word(_ value: Int) -> Data {
        var littleEndian = UInt32(value).littleEndian
        return withUnsafeBytes(of: &littleEndian) { Data($0) }
    }
}
