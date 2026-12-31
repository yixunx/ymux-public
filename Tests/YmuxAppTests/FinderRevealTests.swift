import AppKit
import WebKit
import XCTest
import YmuxCore
@testable import YmuxApp

final class FinderRevealTests: XCTestCase {
    private var folder: URL!
    private var file: URL!
    private var vaults: LocalObsidianVaults { LocalObsidianVaults(projectRoot: "", registered: [folder.path]) }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString + "/Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appendingPathComponent("文 件.md")
        try Data().write(to: file)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder.deletingLastPathComponent())
    }

    func testOnlyExistingAbsoluteLocalPathsAndArtifacts() throws {
        XCTAssertEqual(FinderReveal.path(file.path, remote: false), file)
        for path in ["", "relative", ".", folder.path + "/../Notes", file.path + "\0x", file.path + ".missing", "//host/share"] {
            XCTAssertNil(FinderReveal.path(path, remote: false), path)
        }
        for (artifact, expected) in [
            (GoalArtifact(title: "File", url: file.absoluteString), file!),
            (GoalArtifact(title: "Folder", url: folder.absoluteString), folder!),
            (GoalArtifact(title: "Worktree", worktree: folder.path), folder!)
        ] {
            XCTAssertEqual(FinderReveal.artifact(artifact, remote: false, notePath: nil), expected)
            XCTAssertNil(FinderReveal.artifact(artifact, remote: true, notePath: nil))
        }
        for text in ["", "file://server" + folder.path, "https://example.org" + folder.path, "http://example.org", "file:///missing%00"] {
            XCTAssertNil(FinderReveal.artifact(GoalArtifact(title: "Other", url: text), remote: false, notePath: file.path))
        }
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(FinderReveal.path(file.path, remote: false))
    }

    func testDiscussionAndObsidianLinks() throws {
        let page = try XCTUnwrap(URL(string: "ymux-" + file.absoluteString))
        for url in [file!, page] {
            XCTAssertEqual(FinderReveal.link(url, remote: false, vaults: vaults), file)
            XCTAssertNil(FinderReveal.link(url, remote: true, vaults: vaults))
        }
        let note = try XCTUnwrap(URL(string: "obsidian://open?vault=Notes&file=%E6%96%87%20%E4%BB%B6"))
        let local = FinderReveal.link(note, remote: false, vaults: vaults)
        XCTAssertEqual(local, file)
        XCTAssertEqual(FinderReveal.artifact(GoalArtifact(title: "Note", url: note.absoluteString), remote: false, notePath: local?.path), file)
        for link in ["obsidian://open?vault=Synced&file=%E6%96%87%20%E4%BB%B6", "obsidian://vault/Notes/%E6%96%87%20%E4%BB%B6%23Heading", "obsidian://open?path=" + file.path, "obsidian://" + file.path] {
            XCTAssertEqual(FinderReveal.link(try XCTUnwrap(URL(string: link)), remote: false, vaults: vaults), file)
        }
        let literal = folder.appendingPathComponent("note#literal.md")
        try Data().write(to: literal)
        let literalLink = try XCTUnwrap(URL(string: "obsidian://open?vault=Notes&file=note%23literal"))
        XCTAssertEqual(FinderReveal.link(literalLink, remote: false, vaults: vaults), literal)
        for link in ["obsidian://open?vault=Notes&file=missing", "obsidian://open?vault=Notes&file=../Notes/%E6%96%87%20%E4%BB%B6",
                     "obsidian://open?vault=Notes", "https://example.org", "ymux://goal?id=abcd"] {
            XCTAssertNil(FinderReveal.link(try XCTUnwrap(URL(string: link)), remote: false, vaults: vaults))
        }
    }

    func testOnlyLocalCopiesInsideAttachmentAndCheckoutDirectories() throws {
        let assets = folder.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        let image = assets.appendingPathComponent("test.png")
        let link = try XCTUnwrap(LedgerMarkdown.attachmentURL("assets/test.png"))
        let inline = try XCTUnwrap(LedgerMarkdown.imageURL("assets/test.png"))
        XCTAssertNil(FinderReveal.link(link, remote: true, assets: folder, vaults: vaults))
        try Data().write(to: image)
        for url in [link, inline] {
            XCTAssertEqual(FinderReveal.link(url, remote: true, assets: folder, vaults: vaults), image)
            XCTAssertNil(FinderReveal.link(url, remote: false, vaults: vaults))
        }
        XCTAssertEqual(FinderReveal.reviewFile("assets/test.png", in: folder.path), image)
        XCTAssertNil(FinderReveal.reviewFile("../Notes/assets/test.png", in: folder.path))
        XCTAssertNil(FinderReveal.reviewFile(image.path, in: folder.path))
        XCTAssertNil(FinderReveal.reviewFile("test.png", in: nil))
        try FileManager.default.createSymbolicLink(at: assets.appendingPathComponent("escape"), withDestinationURL: file)
        XCTAssertNil(FinderReveal.reviewFile("escape", in: assets.path))
    }

    @MainActor func testWebMenuUsesOnlyTheClickedLinkOrReviewHeader() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let handler = WebFileMenu()
        handler.install(in: config.userContentController)
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 250), configuration: config)
        let open = ReviewPage.link("open", ["path": file.lastPathComponent, "editor": "code"])
        web.loadHTMLString("""
        <div id="link">\(LedgerMarkdown.inline("[doc](\(file.absoluteString))"))</div>
        <a id="web" href="https://example.org/">web</a><p>other</p>
        <ul class="filelist"><li><a href="#file-c0">file</a></li></ul>
        <section id="file-c0" class="file"><div class="fh"><span class="path">display</span><a href="\(open)">VS Code</a></div></section>
        """, baseURL: nil)
        for _ in 0..<200 {
            if (try? await web.evaluateJavaScript("!!document.querySelector('#link a')") as? Bool) == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        for (selector, remote, visible) in [("#link a", false, true), ("#web", false, false), ("#link a", true, false),
                                            (".filelist a", false, true), (".path", false, true), ("p", false, false), (".path", true, false)] {
            _ = try await web.evaluateJavaScript("document.querySelector('\(selector)').dispatchEvent(new MouseEvent('contextmenu', {bubbles:true}))")
            let menu = NSMenu()
            handler.update(menu, remote: remote, assets: nil, worktree: folder.path)
            XCTAssertEqual(menu.items.map(\.title), visible ? ["Reveal in Finder"] : [], selector)
            let next = NSMenu()
            handler.update(next, remote: false, assets: nil, worktree: folder.path)
            XCTAssertEqual(next.numberOfItems, 0)
        }
    }

    @MainActor func testNativeFeedHitRequiresALocalLinkUnderThePointer() throws {
        let view = FeedProseTextView.SizedProseTextView(usingTextLayoutManager: false)
        view.frame = NSRect(x: 0, y: 0, width: 320, height: 100)
        let markdown = "[`Doc`](\(file.absoluteString)) other"
        guard case .prose(let text) = FeedMarkdownCache.shared.renderFixture(
            for: markdown, fontSize: 16, theme: .graphite, highlightQuery: "Doc"
        ).segments.first else { return XCTFail("Missing linked inline code") }
        XCTAssertEqual(text.string, "Doc other")
        view.textContainer?.replaceLayoutManager(FeedProseLayoutManager())
        view.textStorage?.setAttributedString(text)
        let layout = try XCTUnwrap(view.layoutManager), container = try XCTUnwrap(view.textContainer)
        layout.ensureLayout(for: container)
        let glyph = layout.boundingRect(forGlyphRange: NSRange(location: 1, length: 1), in: container)
        let point = NSPoint(x: glyph.midX + view.textContainerOrigin.x, y: glyph.midY + view.textContainerOrigin.y)
        let link = try XCTUnwrap(text.attribute(.link, at: 1, effectiveRange: nil) as? URL)
        var opened: URL?
        let coordinator = FeedProseTextView.Coordinator { opened = $0 }
        XCTAssertTrue(coordinator.textView(view, clickedOnLink: link, at: 1))
        XCTAssertEqual(opened, file)
        XCTAssertEqual(view.revealTarget(at: point), file)
        XCTAssertNil(view.revealTarget(at: NSPoint(x: 300, y: point.y)))
        view.remote = true
        XCTAssertNil(view.revealTarget(at: point))
    }

    @MainActor func testMenuPreservesOtherItemsAndSelectsExactlyTheClickedURL() {
        _ = NSApplication.shared
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: nil, keyEquivalent: "")
        var selected: [URL] = []
        FinderReveal.add(to: menu, url: nil) { selected.append($0) }
        XCTAssertEqual(menu.items.map(\.title), ["Copy"])
        FinderReveal.add(to: menu, url: file) { selected.append($0) }
        XCTAssertEqual(menu.items.map(\.title), ["Copy", "", "Reveal in Finder"])
        XCTAssertTrue(menu.items[1].isSeparatorItem)
        XCTAssertTrue(selected.isEmpty)
        menu.performActionForItem(at: 2)
        XCTAssertEqual(selected, [file])
    }
}
