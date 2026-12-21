#if os(macOS)
import AppKit
import WebKit
import YmuxMac
#endif
import XCTest
@testable import YmuxCore

/// #256: pictures and files pasted or attached in a review comment box are kept
/// as a discussion reply's are, show on the Review page, and reach the lead as
/// paths it can read.
final class ReviewAttachmentTests: XCTestCase {
    private struct Setup {
        let c: Coordinator, root: URL, repo: ReviewFixture, owner: Session, goal: Goal, guide: ReviewGuide, head: String, assets: URL
        func cleanup() { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: repo.root) }
    }
    @MainActor private func fixture() throws -> Setup {
        let (repo, review, base, head) = try ReviewFixture.feature()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-attach-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/alpha")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        var owner = Session(projectID: project.path, title: "Owner", workspace: project.path, manager: true)
        owner.threadID = "owner-thread"; owner.activity = "Idle"; owner.coordinatorGeneration = 1
        var goal = Goal(managerID: owner.id, title: "Drafts")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.coordinatorGeneration = 1; goal.workState = "human"
        owner.coordinatorGoalID = goal.id
        c.state.sessions = [owner]; c.state.goals = [goal]
        try c.ensureGoalLedger(goal.id)
        let diff = try review.diff(base: base, head: head)
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("Everything", diff.units.map(\.label))]), diff)
        var guide = ReviewGuide(goalID: goal.id, worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "l", notVerified: "n", steps: saved.steps, authorID: owner.id)]
        c.state.goals?[0].reviewGuides = [guide]
        return Setup(c: c, root: root, repo: repo, owner: owner, goal: c.state.goals![0], guide: guide, head: head, assets: c.goalLedgerURL(goal.id)!.deletingLastPathComponent())
    }
    @MainActor private func prompt(_ s: Setup) throws -> (text: String, messages: [SupervisorUpdate], reviewIDs: [String]) {
        let goal = try XCTUnwrap(s.c.state.goals?.first { $0.id == s.goal.id })
        let owner = try XCTUnwrap(s.c.state.sessions.first { $0.id == s.owner.id })
        let messages = try XCTUnwrap(s.c.directReplyMessages(goal, owner: owner))
        let p = try XCTUnwrap(s.c.directReplyPrompt(goal, owner: owner, messages: messages, running: false))
        return (p.text, messages, p.reviewIDs)
    }
    private func png() throws -> Data {
        #if os(macOS)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32)!
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        #else
        return LinuxTestAttachments.png
        #endif
    }
    /// The path inside `markdown`'s `(assets/…)` link.
    private func target(_ markdown: String) -> String { String(markdown.split(separator: "(").last!.dropLast()) }

    #if os(macOS)
    @MainActor func testLongTextPasteReachesLeadAsAReadableFile() throws {
        let s = try fixture(); defer { s.cleanup() }
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        let text = String(repeating: "日志 🧑🏽‍💻\r\n", count: 9000) + "end  "
        board.setString(text, forType: .string)
        let link = try XCTUnwrap(s.c.importGoalLedgerPasteboard(s.goal.id, pasteboard: board))
        XCTAssertTrue(link.hasPrefix("[Pasted.txt](assets/\(s.goal.id)/"))
        try s.c.postGoalLedgerReply(s.goal.id, text: "Explain this:\n" + link, action: nil, clearDraft: true)
        let path = s.assets.appendingPathComponent(target(link)).path
        let delivered = try prompt(s).text
        XCTAssertTrue(delivered.contains(path))
        XCTAssertFalse(delivered.contains("日志"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data(text.utf8))
    }
    #endif

    @MainActor func testPastedFilesReachTheLeadAsPathsInCommentsRepliesAndTools() async throws {
        let s = try fixture(); defer { s.cleanup() }
        // What pasting a picture and a file into the box inserts (the discussion's importer).
        let picture = try s.c.importGoalLedgerImage(s.goal.id, data: png())
        let source = s.root.appendingPathComponent("trace.log"); try Data("trace".utf8).write(to: source)
        let file = try s.c.importGoalLedgerFile(s.goal.id, url: source)
        XCTAssertTrue(picture.hasPrefix("![Image](assets/\(s.goal.id)/") && file.hasPrefix("[trace.log](assets/\(s.goal.id)/"), picture + file)
        let picturePath = s.assets.appendingPathComponent(target(picture)).path, filePath = s.assets.appendingPathComponent(target(file)).path
        XCTAssertTrue(FileManager.default.fileExists(atPath: picturePath) && FileManager.default.fileExists(atPath: filePath))

        let step = s.guide.latest!.steps[0].id
        let comment = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: step, anchor: nil, text: "This looks wrong:\n\n" + picture + "\n\n" + file)
        var p = try prompt(s)
        XCTAssertTrue(p.text.contains("</user_text>\nFiles the user attached, which you can read at these paths:\n- \(target(picture)) is \(picturePath)\n- \(target(file)) is \(filePath)\n</review_comment>"), p.text)
        s.c.completeDirectReply(owner: s.owner, goalID: s.goal.id, messageIDs: Set(p.messages.map(\.id)), entryIDs: [], reviewIDs: p.reviewIDs)

        // A reply with its own picture lists only that one: the lead has the comment.
        let second = try s.c.importGoalLedgerImage(s.goal.id, data: png())
        try await s.c.replyToReviewComment(guideID: s.guide.id, commentID: comment.id, text: "Here it is again " + second)
        p = try prompt(s)
        XCTAssertTrue(p.text.contains("</user_text>\nFiles the user attached, which you can read at these paths:\n- \(target(second)) is \(s.assets.appendingPathComponent(target(second)).path)\n</review_reply>"), p.text)
        XCTAssertFalse(p.text.contains(filePath), "already delivered with the comment")

        // The thread read tool gives each user message's files.
        let read = try await s.c.reviewTool("ymux_read_review_comment", manager: s.owner, args: ["comment_id": comment.id]) as! Object
        let first = (read["comment"] as! Object)["attachments"] as! [Object]
        XCTAssertEqual(first.map { $0["path"] as? String }, [picturePath, filePath])
        XCTAssertEqual(((read["replies"] as! [Object])[0]["attachments"] as! [Object]).map { $0["target"] as? String }, [target(second)])

        // A comment kept to post later lists them for posting too.
        _ = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: step, anchor: nil, text: "Kept " + picture, keep: true)
        let posting = try await s.c.reviewTool("ymux_review_comments_to_post", manager: s.owner, args: ["goal_id": s.goal.id]) as! Object
        let kept = ((posting["guides"] as! [Object])[0]["comments"] as! [Object])[0]
        XCTAssertEqual((kept["attachments"] as! [Object]).map { $0["path"] as? String }, [picturePath])
    }

    @MainActor func testOnlyExistingFilesInsideTheAssetsFolderAreListed() throws {
        let s = try fixture(); defer { s.cleanup() }
        let picture = try s.c.importGoalLedgerImage(s.goal.id, data: png())
        let outside = s.assets.appendingPathComponent("secret.txt"); try Data("x".utf8).write(to: outside)
        let text = [picture, picture, "[x](assets/../secret.txt)", "[y](assets/\(s.goal.id)/missing.png)", "[z](/etc/hosts)", "`[w](assets/a b)`"].joined(separator: "\n")
        XCTAssertEqual(LedgerMarkdown.attachmentPaths(in: text, directory: s.assets).map(\.target), [target(picture)], "once, and nothing outside or missing")
        XCTAssertNil(Coordinator.attachmentNote(["no files"], directory: s.assets))
        XCTAssertNil(Coordinator.attachmentNote([picture], directory: nil))
    }

    @MainActor func testThePageShowsPastedPicturesAndLinksFiles() async throws {
        try skipOnLinux(.markdown)
        let s = try fixture(); defer { s.cleanup() }
        let picture = try s.c.importGoalLedgerImage(s.goal.id, data: png())
        let source = s.root.appendingPathComponent("trace.log"); try Data("trace".utf8).write(to: source)
        let file = try s.c.importGoalLedgerFile(s.goal.id, url: source)
        let step = s.guide.latest!.steps[0].id
        _ = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: step, anchor: nil, text: "See " + picture + "\n\n" + file)
        let guide = try XCTUnwrap(s.c.reviewGuide(s.guide.id))
        let presentation = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let html = ReviewPage.html(presentation, view: .comments, expansion: ReviewExpansion())
        XCTAssertTrue(html.contains("<img class=\"media\" loading=\"lazy\" src=\"ymux-asset://image/\(target(picture))\" alt=\"Image\">"), html)
        XCTAssertTrue(html.contains("href=\"ymux-asset://file/\(target(file))\">trace.log</a>"), html)
        XCTAssertTrue(html.contains("img-src ymux-media: ymux-asset:;"), "the page's CSP allows them")
        // The served picture is the stored file; other requests are refused.
        let served = try XCTUnwrap(LedgerMarkdown.assetImageFile(URL(string: "ymux-asset://image/" + target(picture))!, directory: s.assets))
        XCTAssertEqual(served.path, s.assets.appendingPathComponent(target(picture)).path)
        XCTAssertNil(LedgerMarkdown.assetImageFile(URL(string: "ymux-asset://image/" + target(file))!, directory: s.assets), "only pictures")
        XCTAssertNil(LedgerMarkdown.assetImageFile(URL(string: "ymux-asset://image/assets/../secret.png")!, directory: s.assets))
        XCTAssertNil(LedgerMarkdown.assetImageFile(URL(string: "ymux-media://image/" + target(picture))!, directory: s.assets))
        // A step explanation's stored media still renders, and other image targets stay text.
        XCTAssertEqual(ReviewMedia.html("ymux-media:" + String(repeating: "a", count: 64) + ".png", alt: ""), "<img class=\"media\" loading=\"lazy\" src=\"ymux-media://media/\(String(repeating: "a", count: 64)).png\" alt=\"\">")
        XCTAssertEqual(ReviewMedia.html("https://example.com/x.png", alt: "x"), "![x](https://example.com/x.png)")
    }

    @MainActor func testEveryCommentBoxOffersAttachFiles() {
        var draft = ReviewDraft(guideID: "g", target: .reply("c"), version: 1, title: "Reply", excerpt: "")
        var html = ReviewPage.composer(draft, ReviewPage.Drafts(items: [draft]))
        XCTAssertTrue(html.contains("<a class=\"button\" href=\"ymux-review://attach?d=\(draft.id)\" title=\"Attach files, or paste images and files into the box\">Attach files</a>"), html)
        for target in [ReviewDraft.Target.summary, .step("s"), .lines(path: "a.swift", side: "new", start: 1, end: 1)] {
            let box = ReviewDraft(guideID: "g", target: target, version: 1, title: "Comment", excerpt: "")
            XCTAssertTrue(ReviewPage.composer(box, ReviewPage.Drafts(items: [box])).contains("ymux-review://attach?d=\(box.id)"))
        }
        draft.posting = true
        html = ReviewPage.composer(draft, ReviewPage.Drafts(items: [draft]))
        XCTAssertFalse(html.contains("attach?"), "not while it's being sent")
    }

    // MARK: The page's insertion script, in a real WebKit view with page JavaScript off

    #if os(macOS)  // WKWebView
    private final class Loader: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
    }
    private let loader = Loader()

    @MainActor func testPastedMarkdownGoesIntoTheBoxAtItsSelection() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
        view.navigationDelegate = loader
        let body = "<textarea id=\"draft-a\">\nbefore after</textarea><textarea id=\"draft-b\" readonly>\nsending</textarea><textarea id=\"other\"></textarea>"
        await withCheckedContinuation { continuation in loader.done = continuation; view.loadHTMLString(LedgerMarkdown.document(body), baseURL: nil) }
        func insert(_ draft: String, _ text: String) async throws -> String? {
            try await view.callAsyncJavaScript(ReviewPage.insertDraftTextBody, arguments: ["d": draft, "s": text], contentWorld: .page) as? String
        }
        func value(_ id: String) async throws -> String { try await view.evaluateJavaScript("document.getElementById('\(id)').value") as? String ?? "" }
        // Into the focused box at the caret (the paste path).
        _ = try await view.evaluateJavaScript("(()=>{const t=document.getElementById('draft-a');t.focus();t.setSelectionRange(7,7);return 1})()")
        var result = try await insert("", "![Image](assets/x.png)\n")
        XCTAssertEqual(result, "a")
        var text = try await value("draft-a")
        XCTAssertEqual(text, "before ![Image](assets/x.png)\nafter")
        // Into a named box that has lost focus (Attach files), where its selection was.
        _ = try await view.evaluateJavaScript("(()=>{document.getElementById('draft-a').setSelectionRange(0,0);document.getElementById('other').focus();return 1})()")
        result = try await insert("a", "[f](assets/f)\n")
        XCTAssertEqual(result, "a")
        text = try await value("draft-a")
        XCTAssertEqual(text, "[f](assets/f)\nbefore ![Image](assets/x.png)\nafter")
        // Tab in the focused box (#306): a tab in place of the selection, with the caret after it.
        _ = try await view.evaluateJavaScript("(()=>{const t=document.getElementById('draft-a');t.focus();t.setSelectionRange(14,20);return 1})()")
        result = try await insert("", "\t")
        XCTAssertEqual(result, "a")
        text = try await value("draft-a")
        XCTAssertEqual(text, "[f](assets/f)\n\t ![Image](assets/x.png)\nafter")
        let caret = try await view.evaluateJavaScript("document.getElementById('draft-a').selectionStart") as? Int
        XCTAssertEqual(caret, 15)
        // Not into a box being sent, nor a field that isn't a comment box.
        result = try await insert("b", "x")
        XCTAssertNil(result)
        text = try await value("draft-b")
        XCTAssertEqual(text, "sending")
        _ = try await view.evaluateJavaScript("(()=>{document.getElementById('other').focus();return 1})()")
        result = try await insert("", "x")
        XCTAssertNil(result)
        text = try await value("other")
        XCTAssertEqual(text, "")
    }
    #endif

    #if os(macOS)  // WKWebView
    /// The Review page's web view replaces WebKit's private `paste:` by selector
    /// and calls WebKit's own for an ordinary paste; this fails if WebKit drops it.
    @MainActor func testWebKitStillImplementsPaste() {
        XCTAssertTrue(WKWebView.instancesRespond(to: NSSelectorFromString("paste:")))
        XCTAssertNotNil(class_getInstanceMethod(WKWebView.self, NSSelectorFromString("paste:")))
    }
    #endif
}
