import XCTest
@testable import YmuxCore

/// #417: free-form content in a guided review. Pictures and videos in the summary, content
/// steps (Markdown only, such as an explainer video or the PR's description), and comments
/// on a content step's source lines.
final class ReviewContentStepTests: XCTestCase {
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13])
    static let mp4 = Data([0, 0, 0, 24] + Array("ftypisom".utf8) + [0, 0, 0, 0])
    /// A PR description as an author might write it: a heading, a list, raw HTML and remote pictures.
    static let prDescription = """
    ## What

    Saves the draft before Esc clears it.

    - Store: trims the draft first
    - Tests: cover a blank draft
      - including whitespace only

    <script>alert(1)</script>
    <img width="300" src="https://evil.example/x.png">
    ![screenshot](https://github.com/user-attachments/assets/abc.png)
    """

    struct Fixture {
        let c: Coordinator, lead: Session, goal: Goal, repo: ReviewFixture, head: String, base: String, units: [String], dir: URL
        func save(_ args: Object) async throws -> Object {
            var all: Object = ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s", "least_certain": "l", "not_verified": "n"]
            for (key, value) in args { all[key] = value }
            return try await c.reviewTool("ymux_save_review_guide", manager: lead, args: all) as! Object
        }
    }
    @MainActor func fixture() async throws -> Fixture {
        let (repo, _, _, head) = try ReviewFixture.feature()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-content-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Review PR 7"])
        let listing = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        return Fixture(c: c, lead: lead, goal: goal, repo: repo, head: head, base: string(listing["base"]), units: (1...(listing["units"] as! Int)).map { "U\($0)" }, dir: dir)
    }
    func cleanUp(_ f: Fixture) { try? FileManager.default.removeItem(at: f.repo.root); try? FileManager.default.removeItem(at: f.dir) }

    /// Media in summary, least_certain and not_verified is copied like a step's; a reference
    /// in a field ymux doesn't copy media for, or to a remote picture, is a warning, not dropped unseen.
    @MainActor func testSummaryMediaIsCopiedAndOtherFieldsWarn() async throws {
        let f = try await fixture(); defer { cleanUp(f) }
        let video = f.dir.appendingPathComponent("explainer.mp4"), chart = f.dir.appendingPathComponent("chart.png")
        try Self.mp4.write(to: video); try Self.png.write(to: chart)
        let saved = try await f.save([
            "title": "Draft ![x](\(chart.path))",
            "summary": "Watch first:\n\n![Explainer](\(video.path))", "least_certain": "The chart: ![chart](\(chart.path))",
            "not_verified": "Remote: ![r](https://example.com/r.png)",
            "steps": [["title": "All ![t](\(chart.path))", "explanation": "e", "units": f.units]],
            "comments": [["kind": "nit", "text": "See ![c](\(chart.path))", "step": 1]]])
        let guide = try XCTUnwrap(f.c.reviewGuide(string(saved["guide_id"]))), v1 = try XCTUnwrap(guide.latest)
        let folder = try XCTUnwrap(f.c.reviewMediaFolder(f.goal.id))
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(names.count, 2, "the video and the chart, once"); XCTAssertTrue(names.contains { $0.hasSuffix(".mp4") })
        XCTAssertTrue(v1.summary.contains("![Explainer](ymux-media:") && !v1.summary.contains(video.path), v1.summary)
        XCTAssertTrue(v1.leastCertain.contains("ymux-media:"), v1.leastCertain)
        XCTAssertTrue(v1.notVerified.contains("https://example.com/r.png"), "a remote reference stays as written")
        let warnings = (saved["warnings"] as? [String]) ?? []
        XCTAssertTrue(warnings.contains { $0.hasPrefix("not_verified: https://example.com/r.png isn't loaded") }, "\(warnings)")
        let uncopied = try XCTUnwrap(warnings.first { $0.contains("isn't copied") }, "\(warnings)")
        for field in ["title", "step 1's title", "comment 1"] { XCTAssertTrue(uncopied.contains(field), uncopied) }
        // The summary page plays the video from ymux's own scheme.
        let page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let html = ReviewPage.html(page, view: .summary, expansion: ReviewExpansion())
        XCTAssertTrue(html.contains("<video class=\"media\" controls preload=\"metadata\" src=\"ymux-media://media/"), html)
        // The same summary media counts toward the version's limits: 20 more files fail.
        let many = (0..<ReviewMedia.countLimit).map { i -> String in
            let file = f.dir.appendingPathComponent("p\(i).png"); try? (Self.png + Data([UInt8(i)])).write(to: file); return "![p](\(file.path))"
        }
        do {
            _ = try await f.save(["summary": "![v](\(video.path))", "revises": 1, "steps": [["previous_step": 1, "explanation": many.joined(separator: " ")]]])
            XCTFail("summary and steps share the limit")
        } catch { XCTAssertTrue(error.localizedDescription.contains("at most \(ReviewMedia.countLimit)"), error.localizedDescription) }
    }

    /// A step with no units or context but an explanation saves and revises like any step;
    /// every changed line is still in exactly one step.
    @MainActor func testContentStepsSaveReviseAndKeepEveryLineInOneStep() async throws {
        let f = try await fixture(); defer { cleanUp(f) }
        let video = f.dir.appendingPathComponent("v.mp4"); try Self.mp4.write(to: video)
        let saved = try await f.save(["steps": [["title": "Watch the explainer (3:10)", "explanation": "![Explainer](\(video.path))"],
                                                ["title": "All", "explanation": "e", "units": f.units]]])
        let id = string(saved["guide_id"])
        var guide = try XCTUnwrap(f.c.reviewGuide(id))
        let content = guide.latest!.steps[0]
        XCTAssertTrue(content.isContent); XCTAssertFalse(guide.latest!.steps[1].isContent)
        XCTAssertTrue(content.explanation.hasPrefix("![Explainer](ymux-media:"), content.explanation)
        XCTAssertFalse(((saved["warnings"] as? [String]) ?? []).contains { $0.contains("one file") })
        // It renders only its Markdown, with viewed and step comment controls.
        var page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let html = ReviewPage.html(page, view: .step(content.id), expansion: ReviewExpansion())
        XCTAssertTrue(html.contains("<video class=\"media\""), html)
        XCTAssertFalse(html.contains("<section class=\"file"), "no code")
        XCTAssertTrue(html.contains("ymux-review://stepcomment?step=\(content.id)") && html.contains("ymux-review://viewed?"), html)
        XCTAssertEqual(page.steps[0].lineCount, 0)
        // The summary's list of steps calls it text, not "0 lines".
        let summary = ReviewPage.html(page, view: .summary, expansion: ReviewExpansion())
        XCTAssertTrue(summary.contains("Watch the explainer (3:10)</a> <span class=\"muted\">text</span>"), summary)
        // Viewed; a revision that keeps its text keeps the mark, one that changes it doesn't.
        try f.c.setReviewStepViewed(guideID: id, stepID: content.id, fingerprint: page.steps[0].fingerprint)
        _ = try await f.save(["revises": 1, "steps": [["previous_step": 1], ["previous_step": 2]]])
        guide = try XCTUnwrap(f.c.reviewGuide(id)); page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(guide.latest!.steps[0].id, content.id); XCTAssertTrue(page.steps[0].viewed)
        _ = try await f.save(["revises": 2, "steps": [["previous_step": 1, "explanation": "New text", "revision_note": "Shorter"], ["previous_step": 2]]])
        guide = try XCTUnwrap(f.c.reviewGuide(id)); page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(guide.latest!.steps[0].explanation, "New text"); XCTAssertTrue(guide.latest!.steps[0].isContent)
        XCTAssertFalse(page.steps[0].viewed); XCTAssertTrue(page.steps[0].changed)
        // A rewrite with the same text carries the mark to the new step's ID too.
        try f.c.setReviewStepViewed(guideID: id, stepID: content.id, fingerprint: page.steps[0].fingerprint)
        _ = try await f.save(["steps": [["title": "Watch", "explanation": "New text"], ["title": "All", "explanation": "e", "units": f.units]]])
        guide = try XCTUnwrap(f.c.reviewGuide(id))
        XCTAssertNotEqual(guide.latest!.steps[0].id, content.id)
        XCTAssertTrue(ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil)).steps[0].viewed)

        // Every changed line still in exactly one step: a content step doesn't excuse a missing line or a double one.
        do { _ = try await f.save(["steps": [["title": "Video", "explanation": "v"], ["title": "Some", "explanation": "e", "units": Array(f.units.dropLast())]]]); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("Changed lines in no step"), error.localizedDescription) }
        do { _ = try await f.save(["steps": [["title": "Video", "explanation": "v", "units": [f.units[0]]], ["title": "All", "explanation": "e", "units": f.units]]]); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("Assigned twice"), error.localizedDescription) }
        // A content step needs its explanation.
        do { _ = try await f.save(["steps": [["title": "Empty"], ["title": "All", "explanation": "e", "units": f.units]]]); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("Step 1: explanation must be"), error.localizedDescription) }
    }

    /// A continued code step whose units are all gone is still an error, not a content step.
    func testAContinuedCodeStepThatLostItsUnitsIsAnError() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let all = diff.units.map { "U\($0.number)" }
        let first = try ReviewFixture.resolve([ReviewStepInput(title: "Code", explanation: "e", units: all)], diff)
        var previous = ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "l", notVerified: "n", steps: first.steps, authorID: "lead")
        previous.steps[0].refs = [ReviewRef(unit: "L:gone:0000")]
        XCTAssertThrowsError(try ReviewGuides.resolve([ReviewStepInput(title: nil, explanation: nil, units: [], previousStep: 1), ReviewStepInput(title: "All", explanation: "e", units: all)],
                                                      diff: diff, previous: previous, summary: "s", leastCertain: "l", notVerified: "n", head: head, headLines: { _ in nil })) { error in
            XCTAssertTrue(error.localizedDescription.contains("none of the units of the step it continues"), error.localizedDescription)
        }
    }

    /// The reviewer comments on lines of a content step's text like code: the lead gets the
    /// step, the source lines and the quoted text, and comments_to_post lists the same place.
    @MainActor func testTextLineCommentsCarryTheirPlace() async throws {
        let f = try await fixture(); defer { cleanUp(f) }
        let saved = try await f.save(["pull_request": "https://github.com/owner/repo/pull/7",
                                      "steps": [["title": "PR description", "explanation": Self.prDescription], ["title": "All", "explanation": "e", "units": f.units]]])
        let id = string(saved["guide_id"])
        var guide = try XCTUnwrap(f.c.reviewGuide(id))
        let step = guide.latest!.steps[0], lines = step.explanationLines
        XCTAssertEqual(lines[5], "- Tests: cover a blank draft")
        // Blocks carry their source lines; a top-level list item covers its sublist.
        var page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        var html = ReviewPage.html(page, view: .step(step.id), expansion: ReviewExpansion())
        XCTAssertTrue(html.contains("<div class=\"md text\" data-step=\"\(step.id)\">"), html)
        XCTAssertTrue(html.contains("<div class=\"tb\" data-s=\"1\" data-e=\"1\">"), html)
        XCTAssertTrue(html.contains("<li class=\"tb\" data-s=\"6\" data-e=\"7\">"), html)
        XCTAssertTrue(html.contains("ymux-review://text?e=7&amp;s=6&amp;step=\(step.id)"), html)

        // A wrong quote is refused; the right one is sent to the lead with its place.
        let wrong = ReviewAnchor.text(start: 6, end: 7, head: f.head, lines: ["- something else", "  - including whitespace only"])
        do { _ = try await f.c.postReviewComment(guideID: id, version: 1, stepID: step.id, anchor: wrong, text: "x"); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("aren't in the step's text"), error.localizedDescription) }
        do { _ = try await f.c.postReviewComment(guideID: id, version: 1, stepID: guide.latest!.steps[1].id, anchor: ReviewAnchor.text(start: 1, end: 1, head: f.head, lines: ["e"]), text: "x"); XCTFail("only a content step's text") }
        catch {}
        let anchor = ReviewAnchor.text(start: 6, end: 7, head: f.head, lines: Array(lines[5...6]))
        let sent = try await f.c.postReviewComment(guideID: id, version: 1, stepID: step.id, anchor: anchor, text: "The tests don't cover whitespace.")
        let message = try XCTUnwrap(f.c.state.supervisorUpdates?.last { $0.kind.hasPrefix("Review") }?.detail)
        XCTAssertTrue(message.contains("<review_comment comment_id=\"\(sent.id)\""), message)
        XCTAssertTrue(message.contains("step=\"1\"") && message.contains("step_title=\"PR description\"") && message.contains("on=\"step_text\"") && message.contains("lines=\"6-7\""), message)
        XCTAssertFalse(message.contains("file="), message)
        XCTAssertTrue(message.contains("lines 6-7 of step 1's text") && message.contains("6  - Tests: cover a blank draft") && message.contains("7    - including whitespace only"), message)
        // The whole thread from the read tool says the same.
        let read = try await f.c.reviewTool("ymux_read_review_comment", manager: f.lead, args: ["comment_id": sent.id]) as! Object
        XCTAssertEqual(read["on"] as? String, "step_text"); XCTAssertEqual(read["lines"] as? String, "6-7"); XCTAssertEqual(read["step"] as? Int, 1)
        XCTAssertEqual(read["quoted_lines"] as? [String], anchor.lines); XCTAssertNil(read["file"])

        // Kept to post: comments_to_post lists the same place.
        let kept = try await f.c.postReviewComment(guideID: id, version: 1, stepID: step.id, anchor: ReviewAnchor.text(start: 3, end: 3, head: f.head, lines: [lines[2]]),
                                                   text: "Does it? Esc still clears it.", keep: true)
        let toPost = try await f.c.reviewTool("ymux_review_comments_to_post", manager: f.lead, args: ["goal_id": f.goal.id]) as! Object
        let entry = try XCTUnwrap(((toPost["guides"] as? [Object])?.first?["comments"] as? [Object])?.first { string($0["comment_id"]) == kept.id })
        XCTAssertEqual(entry["on"] as? String, "step_text"); XCTAssertEqual(entry["step"] as? Int, 1); XCTAssertEqual(entry["step_title"] as? String, "PR description")
        XCTAssertEqual(entry["start_line"] as? Int, 3); XCTAssertEqual(entry["end_line"] as? Int, 3)
        XCTAssertEqual(entry["quoted_lines"] as? [String], ["Saves the draft before Esc clears it."]); XCTAssertNil(entry["file"]); XCTAssertNil(entry["commit"])
        XCTAssertTrue(string(toPost["note"]).contains("on step_text"), string(toPost["note"]))

        // On the page: the thread follows the block it's on, and the sidebar names its lines.
        guide = try XCTUnwrap(f.c.reviewGuide(id)); page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        html = ReviewPage.html(page, view: .step(step.id), expansion: ReviewExpansion())
        let item = try XCTUnwrap(html.range(of: "<li class=\"tb\" data-s=\"6\""))
        let thread = try XCTUnwrap(html.range(of: "id=\"comment-\(sent.id)\""))
        let nextItem = html.range(of: "<div class=\"tb\" data-s=\"9\"")
        XCTAssertTrue(item.upperBound < thread.lowerBound && (nextItem.map { thread.upperBound < $0.lowerBound } ?? true), "under its list item")
        let draft = ReviewDraft(guideID: id, target: .text(step: step.id, start: 6, end: 7), stepID: step.id, version: 1, title: "Comment on these lines", excerpt: "")
        let withDraft = ReviewPage.html(page, view: .step(step.id), expansion: ReviewExpansion(), drafts: [draft])
        let block = try XCTUnwrap(withDraft.range(of: "<li class=\"tb\" data-s=\"6\""))
        let draftBox = try XCTUnwrap(withDraft.range(of: "id=\"composer-\(draft.id)\""))
        let existing = try XCTUnwrap(withDraft.range(of: "id=\"comment-\(sent.id)\""))
        XCTAssertLessThan(block.lowerBound, draftBox.lowerBound)
        XCTAssertLessThan(draftBox.lowerBound, existing.lowerBound)
        let threads = page.threads(on: .step(step.id))
        XCTAssertEqual(threads.map(\.comment.id), [kept.id, sent.id], "by line")
        XCTAssertEqual(page.place(of: threads[1]), "Text lines 6–7")
        XCTAssertEqual(page.steps[0].openComments, 1)
        let comments = ReviewPage.html(page, view: .comments, expansion: ReviewExpansion())
        XCTAssertTrue(try XCTUnwrap(threadHTML(comments, sent.id)).contains("Step 1 · Text lines 6–7"), comments)

        // A revision that moves the lines keeps the comment on them; one that drops them makes it outdated.
        _ = try await f.save(["revises": 1, "steps": [["previous_step": 1, "explanation": "Intro line\n\n" + Self.prDescription], ["previous_step": 2]]])
        guide = try XCTUnwrap(f.c.reviewGuide(id)); page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(page.comments.first { $0.comment.id == sent.id }?.range, 8...9)
        _ = try await f.save(["revises": 2, "steps": [["previous_step": 1, "explanation": "Rewritten"], ["previous_step": 2]]])
        guide = try XCTUnwrap(f.c.reviewGuide(id)); page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(page.comments.first { $0.comment.id == sent.id }?.outdated, true)
        XCTAssertEqual(page.place(of: page.comments.first { $0.comment.id == sent.id }!), "Text (outdated)")
    }

    /// The PR description is untrusted Markdown: no raw HTML, no remote pictures, and a
    /// remote picture doesn't stop the description from being pasted as it is.
    @MainActor func testThePRDescriptionIsUntrustedMarkdown() async throws {
        let f = try await fixture(); defer { cleanUp(f) }
        let saved = try await f.save(["pull_request": "https://github.com/owner/repo/pull/7",
                                      "steps": [["title": "PR description", "explanation": Self.prDescription], ["title": "All", "explanation": "e", "units": f.units]]])
        let guide = try XCTUnwrap(f.c.reviewGuide(string(saved["guide_id"])))
        XCTAssertEqual(guide.latest!.steps[0].explanation, Self.prDescription, "kept exactly as written")
        XCTAssertTrue(((saved["warnings"] as? [String]) ?? []).contains { $0.hasPrefix("Step 1: https://github.com/user-attachments/assets/abc.png isn't loaded") })
        let page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let html = ReviewPage.html(page, view: .step(guide.latest!.steps[0].id), expansion: ReviewExpansion())
        XCTAssertFalse(html.contains("<script>alert"), html); XCTAssertTrue(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"), html)
        XCTAssertFalse(html.contains("<img width"), html)
        XCTAssertFalse(html.contains("src=\"https://"), "no remote picture loads")
        XCTAssertTrue(html.contains("script-src 'none'") && html.contains("img-src ymux-media: ymux-asset:; media-src ymux-media:"), "the page's policy")
        // The agent is told to paste it verbatim as the first content step.
        let guideText = Coordinator.pullRequestReviewGuide
        XCTAssertTrue(guideText.contains("titled \"PR description\"") && guideText.contains("exactly as its author wrote it") && guideText.contains("don't rewrite"), guideText)
    }

    /// Blocks and list items get their source lines; rendering without blocks is unchanged.
    func testMarkdownSourceBlocks() {
        let markdown = "# Title\n\nPara one\nPara two\n\n```\ncode\n```\n\n1. a\n   - a1\n\n2. b\n\n| x | y |\n|---|---|\n| 1 | 2 |"
        var seen: [ClosedRange<Int>] = []
        let html = LedgerMarkdown.render(markdown, blocks: .init(open: { seen.append($0); return "" }, after: { _ in "" }))
        XCTAssertEqual(seen, [1...1, 3...3, 4...4, 6...8, 10...11, 13...13, 15...17])
        XCTAssertEqual(html.replacingOccurrences(of: #"<div class="tb" data-s="\d+" data-e="\d+">"#, with: "", options: .regularExpression)
                           .replacingOccurrences(of: #" class="tb" data-s="\d+" data-e="\d+""#, with: "", options: .regularExpression)
                           .replacingOccurrences(of: "</p></div>", with: "</p>").replacingOccurrences(of: "</h1></div>", with: "</h1>")
                           .replacingOccurrences(of: "</pre></div>", with: "</pre>").replacingOccurrences(of: "</table></div></div>", with: "</table></div>"),
                       LedgerMarkdown.render(markdown))
    }

    private func threadHTML(_ html: String, _ id: String) -> String? {
        guard let start = html.range(of: "id=\"comment-\(id)\"") else { return nil }
        let rest = html[start.lowerBound...]
        return String(rest[..<(rest.range(of: "<div class=\"thread ")?.lowerBound ?? rest.endIndex)])
    }
}
