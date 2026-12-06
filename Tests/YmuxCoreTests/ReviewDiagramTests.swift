import XCTest
@testable import YmuxCore

/// The optional diagram in a guided review's summary (#188 round 2).
final class ReviewDiagramTests: XCTestCase {
    private func parse(_ value: Any?, steps: Int = 3) -> (ReviewDiagram?, [Int?], [String]) {
        let result = ReviewDiagram.parse(value, stepCount: steps)
        if case .diagram(let diagram, let numbers) = result.parsed { return (diagram, numbers, result.errors) }
        return (nil, [], result.errors)
    }

    func testValidationListsEveryProblem() {
        let (_, _, errors) = parse(["nodes": [["id": "a", "label": "Store", "step": 4], ["id": "a", "label": "Again"], ["id": "b", "label": "", "kind": "x"],
                                              ["id": "c", "label": "UI", "kind": "shiny", "group": "nope"]],
                                    "edges": [["from": "a", "to": "zzz"], ["from": "c", "to": "c"], ["from": "a", "to": "c", "label": String(repeating: "x", count: 41)]],
                                    "colour": "red"])
        let text = errors.joined(separator: "\n")
        for part in ["unknown field colour", "node a's step must be a step number from 1 to 3", "node id a is used twice", "node b's label", "node c's kind", "node c's group",
                     "edge 1's from and to", "edge 2 goes from c to itself", "edge 3's label"] {
            XCTAssertTrue(text.contains(part), part + " in:\n" + text)
        }
        XCTAssertTrue(parse(["nodes": (0..<41).map { ["id": "n\($0)", "label": "N"] }]).2.contains { $0.contains("at most 40 nodes") })
        XCTAssertFalse(parse("a picture").2.isEmpty)
        // Absent, null and an empty diagram.
        if case .absent = ReviewDiagram.parse(nil, stepCount: 1).parsed {} else { XCTFail() }
        if case .absent = ReviewDiagram.parse(NSNull(), stepCount: 1).parsed {} else { XCTFail() }
        if case .removed = ReviewDiagram.parse(["nodes": []], stepCount: 1).parsed {} else { XCTFail() }
        XCTAssertFalse(parse(["nodes": [], "edges": [["from": "a", "to": "b"]]]).2.isEmpty)
        // A good one keeps step numbers aside until the steps have IDs.
        let (diagram, numbers, none) = parse(["nodes": [["id": "s", "label": "Store", "kind": "changed", "step": 2, "group": "core"], ["id": "u", "label": "UI"]],
                                              "edges": [["from": "u", "to": "s", "label": "saves"], ["from": "u", "to": "s", "label": "saves"]], "groups": [["id": "core", "label": "YmuxCore"], ["id": "unused", "label": "Empty"]]])
        XCTAssertEqual(none, []); XCTAssertEqual(numbers, [2, nil])
        XCTAssertEqual(diagram?.edges.count, 1, "duplicate edges collapse"); XCTAssertEqual(diagram?.groups.map(\.id), ["core"], "groups without nodes are dropped")
        let steps = [ReviewStep(title: "One", explanation: "", refs: []), ReviewStep(title: "Two", explanation: "", refs: [])]
        let linked = diagram!.linked(numbers, to: steps)
        XCTAssertEqual(linked.nodes.map(\.stepID), [steps[1].id, nil])
        XCTAssertEqual(linked.carried(to: [steps[0]]).nodes[0].stepID, nil, "a link to a step the revision drops goes")
    }

    func testLayoutLayersFollowEdgesAndNothingOverlaps() {
        // A chain with a cycle back to the start, a fan-out, two groups and ungrouped nodes.
        var nodes: [ReviewDiagram.Node] = []
        for i in 0..<14 { nodes.append(.init(id: "n\(i)", label: i == 3 ? "A rather long component name that has to wrap onto more lines than three lines can hold" : i == 5 ? "保存草稿并在按下 Esc 之前写入磁盘" : "Node \(i)", kind: ["new", "changed", "existing", "external", nil][i % 5], stepID: i % 3 == 0 ? "s\(i)" : nil, group: i < 5 ? "core" : i < 9 ? "app" : nil)) }
        var edges = (0..<13).map { ReviewDiagram.Edge(from: "n\($0)", to: "n\($0 + 1)", label: $0 % 4 == 0 ? "calls" : nil) }
        edges += [.init(from: "n13", to: "n0"), .init(from: "n2", to: "n9"), .init(from: "n2", to: "n10"), .init(from: "n2", to: "n11")]
        let diagram = ReviewDiagram(nodes: nodes, edges: edges, groups: [.init(id: "core", label: "YmuxCore"), .init(id: "app", label: "YmuxApp")])
        let layout = diagram.layout()
        XCTAssertEqual(layout.nodes.count, 14)
        // Every edge but the one that closes the cycle points down a layer or more.
        for edge in edges.dropLast(4) where edge.to != "n0" {
            let a = Int(edge.from.dropFirst())!, b = Int(edge.to.dropFirst())!
            XCTAssertLessThan(layout.layers[a], layout.layers[b], "\(edge.from) → \(edge.to)")
        }
        for i in layout.nodes.indices {
            for j in layout.nodes.indices where j > i { XCTAssertFalse(layout.nodes[i].intersects(layout.nodes[j]), "nodes \(i) and \(j) overlap") }
            XCTAssertGreaterThanOrEqual(layout.nodes[i].x, 0); XCTAssertLessThanOrEqual(layout.nodes[i].maxX, layout.width)
            XCTAssertLessThanOrEqual(layout.nodes[i].maxY, layout.height)
        }
        XCTAssertEqual(layout.groups.count, 2)
        XCTAssertFalse(layout.groups[0].box.intersects(layout.groups[1].box), "group boxes never overlap")
        for (g, box) in layout.groups {
            for (i, node) in nodes.enumerated() where node.group == diagram.groups[g].id {
                XCTAssertTrue(box.x <= layout.nodes[i].x && layout.nodes[i].maxX <= box.maxX && box.y <= layout.nodes[i].y && layout.nodes[i].maxY <= box.maxY, "group \(g) holds node \(i)")
            }
            for (i, node) in nodes.enumerated() where node.group != diagram.groups[g].id { XCTAssertFalse(box.intersects(layout.nodes[i]), "group \(g) doesn't cover node \(i)") }
        }
        XCTAssertEqual(layout.lines[3].count, 3); XCTAssertTrue(layout.lines[3][2].hasSuffix("…"))
        XCTAssertGreaterThan(layout.lines[5].count, 1, "CJK text wraps without spaces")
        XCTAssertEqual(layout.edges.count, edges.count)
        XCTAssertEqual(diagram.layout(), layout, "the layout is deterministic")
    }

    func testSVGEscapesTextAndLinksOnlyNodesWithSteps() {
        let diagram = ReviewDiagram(nodes: [.init(id: "a", label: "<script>alert(1)</script>", kind: "new", stepID: "S1"), .init(id: "b", label: "Plain & simple")],
                                    edges: [.init(from: "a", to: "b", label: "\"sends\" <x>")])
        let svg = diagram.svg(step: { $0 == "S1" ? 2 : nil }, link: { "ymux-review://view?step=" + $0 }, escape: LedgerMarkdown.escape)
        XCTAssertFalse(svg.contains("<script>")); XCTAssertTrue(svg.contains("&lt;script&gt;"))
        XCTAssertTrue(svg.contains("Plain &amp; simple"))
        XCTAssertTrue(svg.contains("<a href=\"ymux-review://view?step=S1\">")); XCTAssertEqual(svg.components(separatedBy: "<a ").count, 2)
        XCTAssertTrue(svg.contains("Step 2 ›")); XCTAssertTrue(svg.contains("rd-new")); XCTAssertTrue(svg.contains("rd-plain"))
        XCTAssertFalse(svg.contains("<x>"))
    }

    @MainActor func testSaveKeepsTheDiagramAcrossRevisionsAndShowsItInTheSummary() async throws {
        let (repo, review, _, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-diagram-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Drafts"])
        let base = try review.mergeBase(review.commit("main"), head)
        let units = try review.diff(base: base, head: head).units.map(\.label)
        func save(_ extra: Object) async throws -> Object {
            var args: Object = ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "Drafts survive Esc", "least_certain": "l", "not_verified": "n",
                                "steps": [["title": "Store the draft", "explanation": "x", "units": [units[0]]], ["title": "Everything else", "explanation": "y", "units": Array(units.dropFirst())]]]
            for (k, v) in extra { args[k] = v }
            return try await c.reviewTool("ymux_save_review_guide", manager: lead, args: args) as! Object
        }
        // A bad diagram is listed with the other problems and nothing is saved.
        do { _ = try await save(["diagram": ["nodes": [["id": "s", "label": "Store", "step": 9]]]]); XCTFail("bad step") }
        catch { XCTAssertTrue(error.localizedDescription.contains("node s's step must be a step number from 1 to 2"), error.localizedDescription) }
        XCTAssertNil(c.state.goals?.first?.reviewGuides)
        let diagram: Object = ["nodes": [["id": "s", "label": "Draft store", "kind": "new", "step": 1], ["id": "u", "label": "Composer", "kind": "changed", "step": 2], ["id": "d", "label": "Disk", "kind": "external"]],
                               "edges": [["from": "u", "to": "s", "label": "saves"], ["from": "s", "to": "d"]]]
        let first = try await save(["diagram": diagram])
        XCTAssertEqual(first["diagram"] as? String, "3 nodes, 2 edges")
        let guideID = string(first["guide_id"])
        var guide = try XCTUnwrap(c.reviewGuide(guideID))
        XCTAssertEqual(guide.latest?.diagram?.nodes.map(\.stepID), [guide.latest!.steps[0].id, guide.latest!.steps[1].id, nil])
        // The summary draws it, with step links and a legend.
        let source = ReviewSource.load(guide, version: nil, load: [])
        let html = ReviewPage.html(ReviewPresentation(guide: guide, source: source), view: .summary, expansion: ReviewExpansion())
        XCTAssertTrue(html.contains("<svg class=\"rd\"")); XCTAssertTrue(html.contains("ymux-review://view?step=" + guide.latest!.steps[0].id))
        XCTAssertTrue(html.contains("Outside this change")); XCTAssertTrue(html.contains("Click a component"))
        // A revision that continues only step 2 keeps the diagram and that link.
        let marked = ReviewGuides.summaryFingerprint(guide.latest!)
        _ = try await save(["revises": 1, "steps": [["title": "Everything at once", "explanation": "z", "units": [units[0]]], ["previous_step": 2]]])
        guide = try XCTUnwrap(c.reviewGuide(guideID))
        XCTAssertEqual(guide.latest?.diagram?.nodes.map(\.stepID), [nil, guide.versions[0].steps[1].id, nil])
        XCTAssertNotEqual(ReviewGuides.summaryFingerprint(guide.latest!), marked, "a changed diagram shows the summary as changed")
        // Removing it.
        let removed = try await save(["revises": 2, "diagram": ["nodes": []]])
        XCTAssertEqual(removed["diagram"] as? String, "none"); XCTAssertNil(c.reviewGuide(guideID)?.latest?.diagram)
        // A version without a diagram keeps its old fingerprint.
        var plain = guide.latest!; plain.diagram = nil
        XCTAssertEqual(ReviewGuides.summaryFingerprint(plain), ReviewDiff.hash([plain.summary, plain.leastCertain, plain.notVerified].joined(separator: "\u{1}")))
    }
}
