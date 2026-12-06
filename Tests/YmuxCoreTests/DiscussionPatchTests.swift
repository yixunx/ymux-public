import XCTest
@testable import YmuxCore

final class DiscussionPatchTests: XCTestCase {
    private func block(_ id: String, _ text: String = "") -> DiscussionPatch.Block { .init(id: id, html: "<div id=\"\(id)\">\(text)</div>") }
    private func id(_ html: String) -> String? {
        guard let start = html.range(of: "id=\""), let end = html[start.upperBound...].firstIndex(of: "\"") else { return nil }
        return String(html[start.upperBound..<end])
    }
    private func check(_ old: [DiscussionPatch.Block], _ new: [DiscussionPatch.Block], file: StaticString = #filePath, line: UInt = #line) -> [DiscussionPatch.Operation]? {
        guard let operations = DiscussionPatch.operations(from: old, to: new) else { return nil }
        XCTAssertEqual(DiscussionPatch.apply(operations, to: old, id: id), new, file: file, line: line)
        return operations
    }

    func testSlidingWindowAppendsAndRemovesWithoutReload() throws {
        // Ten trailing entries: a new post drops the oldest into the hidden gap.
        let old = [block("entry-0"), block("gap", "5 hidden")] + (6...15).map { block("entry-\($0)") }
        let new = [block("entry-0"), block("gap", "6 hidden")] + (7...16).map { block("entry-\($0)") }
        let operations = try XCTUnwrap(check(old, new))
        XCTAssertEqual(operations, [.remove("entry-6"), .replace("gap", new[1].html), .insert(before: nil, new.last!.html)])
    }

    func testEditsReplaceInPlaceAndIdenticalListsNeedNothing() throws {
        let old = (0..<5).map { block("entry-\($0)") }
        XCTAssertEqual(check(old, old), [])
        var new = old; new[2] = block("entry-2", "edited")
        XCTAssertEqual(check(old, new), [.replace("entry-2", new[2].html)])
    }

    func testReorderAndDuplicateIDsFallBackToReload() {
        let old = (0..<4).map { block("entry-\($0)") }
        XCTAssertNil(DiscussionPatch.operations(from: old, to: [old[1], old[0], old[2], old[3]]))
        XCTAssertNil(DiscussionPatch.operations(from: old, to: old + [old[0]]))
    }

    func testRandomChangesAlwaysPatchToTheNewList() {
        var generator = SystemRandomNumberGenerator()
        var next = 100
        for _ in 0..<2000 {
            let old = (0..<Int.random(in: 0...12, using: &generator)).map { block("entry-\($0)", "v0") }
            var new = old
            for _ in 0..<Int.random(in: 0...6, using: &generator) {
                switch Int.random(in: 0...3, using: &generator) {
                case 0: new.insert(block("entry-\(next)"), at: Int.random(in: 0...new.count, using: &generator)); next += 1
                case 1: if !new.isEmpty { new.remove(at: Int.random(in: 0..<new.count, using: &generator)) }
                case 2: if !new.isEmpty { let i = Int.random(in: 0..<new.count, using: &generator); new[i] = block(new[i].id, "v\(next)"); next += 1 }
                default: new.append(block("entry-\(next)")); next += 1
                }
            }
            XCTAssertNotNil(check(old, new), "\(old.map(\.id)) -> \(new.map(\.id))")
        }
    }

    func testScriptEscapesContentAsData() {
        let script = DiscussionPatch.script([.insert(before: nil, "<div id=\"x\">\"quote\" </script>\\</div>")], container: "thread", reveal: false)
        XCTAssertTrue(script.contains(#"\"quote\""#))
        XCTAssertTrue(script.hasPrefix("(()=>{") && script.hasSuffix("})()"))
    }
}
