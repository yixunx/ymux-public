import XCTest
@testable import YmuxCore

/// Syntax highlighting in the Review tab (#188 round 2).
final class ReviewHighlightTests: XCTestCase {
    func testLanguagesByNameExtensionAndShebang() {
        let cases: [(String, String?)] = [
            ("Sources/A.swift", "swift"), ("Package.swift", "swift"), ("app/Main.kt", "kotlin"), ("build.gradle.kts", "kotlin"), ("a/B.java", "java"), ("main.go", "go"), ("lib.rs", "rust"),
            ("x.py", "python"), ("x.ts", "typescript"), ("x.tsx", "typescript"), ("x.js", "javascript"), ("x.jsx", "javascript"), ("x.mjs", "javascript"),
            ("x.c", "c"), ("x.h", "cpp"), ("x.cpp", "cpp"), ("x.m", "objectivec"), ("x.mm", "objectivec"), ("x.cs", "csharp"), ("x.rb", "ruby"), ("Gemfile", "ruby"),
            ("x.php", "php"), ("run.sh", "bash"), ("x.zsh", "bash"), ("q.sql", "sql"), ("ci.yml", "yaml"), ("x.yaml", "yaml"), ("package.json", "json"), ("Cargo.toml", "ini"),
            ("README.md", "markdown"), ("index.html", "xml"), ("Info.plist", "xml"), ("a.css", "css"), ("a.scss", "scss"), ("Dockerfile", "dockerfile"), ("Dockerfile.dev", "dockerfile"),
            ("Makefile", "makefile"), ("build.gradle", "groovy"), ("api.proto", "protobuf"), ("CMakeLists.txt", "cmake"), ("x.lua", "lua"), ("x.scala", "scala"), ("x.dart", "dart"),
            ("x.ex", "elixir"), ("x.hs", "haskell"), ("x.ps1", "powershell"), ("notes.txt", nil), ("LICENSE", nil), ("image.png", nil),
        ]
        for (path, language) in cases { XCTAssertEqual(ReviewHighlight.language(path: path), language, path) }
        XCTAssertEqual(ReviewHighlight.language(path: "scripts/release", firstLine: "#!/usr/bin/env bash"), "bash")
        XCTAssertEqual(ReviewHighlight.language(path: "tool", firstLine: "#!/usr/bin/env -S python3 -u"), "python")
        XCTAssertNil(ReviewHighlight.language(path: "notes", firstLine: "hello"))
    }

    func testEveryMappedLanguageIsInTheEmbeddedHighlighter() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        for language in Set(ReviewHighlight.extensions.values).union(ReviewHighlight.names.values).sorted() {
            XCTAssertNotNil(ReviewHighlight.lines(["x \(language)"], language: language), language + " isn't registered")
        }
        XCTAssertNil(ReviewHighlight.lines(["x"], language: "no-such-language"))
    }

    func testMultiLineTokensAreSplitPerLineAndTextIsEscaped() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        let lines = try XCTUnwrap(ReviewHighlight.lines(["/* a comment", "   that ends here */", "let s = \"<script>&\"\r", "func f() {}"], language: "swift"))
        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines[0].hasPrefix("<span class=\"hljs-comment\">")); XCTAssertTrue(lines[1].hasPrefix("<span class=\"hljs-comment\">"), "the comment continues on line 2")
        for line in lines { XCTAssertEqual(line.components(separatedBy: "<span").count, line.components(separatedBy: "</span>").count, "spans close on their line: " + line) }
        XCTAssertTrue(lines[2].contains("<span class=\"hljs-keyword\">let</span>"))
        XCTAssertFalse(lines[2].contains("<script>")); XCTAssertTrue(lines[2].contains("&lt;script&gt;&amp;"))
        XCTAssertTrue(lines[2].contains("<span class=\"cr\""), "a CR still shows as ␍")
        XCTAssertTrue(lines[3].contains("hljs-title"))
        // Anything but spans and the five entities is refused, and class names are cleaned.
        XCTAssertNil(ReviewHighlight.split("<img src=x>", lineCount: 1))
        XCTAssertEqual(ReviewHighlight.split("<span class=\"a\\\" onload=\"x\">t</span>\nu", lineCount: 2), nil)
        XCTAssertEqual(ReviewHighlight.split("<span class=\"hljs-x y_z\">a&lt;b</span>", lineCount: 1), ["<span class=\"hljs-x y_z\">a&lt;b</span>"])
    }

    func testTextOutsideASCIIComesBackUnchanged() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        // `readline()` in `jsc` reads stdin as Latin-1, which turned … into â, U+0080, ¦.
        let source = "let title = \"Delete… “中文” é 😀\" // 注释"
        let line = try XCTUnwrap(ReviewHighlight.lines([source], language: "swift")?.first)
        let shown = line.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression).replacingOccurrences(of: "&quot;", with: "\"")
        XCTAssertEqual(shown, source)
    }

    func testResultsAreCachedByContent() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        let text = (1...50).map { "let value\($0) = \($0) // \(UUID().uuidString)" }
        let before = ReviewHighlight.Engine.shared.runs
        XCTAssertNotNil(ReviewHighlight.lines(text, language: "swift")); XCTAssertNotNil(ReviewHighlight.lines(text, language: "swift"))
        XCTAssertEqual(ReviewHighlight.Engine.shared.runs, before + 1)
    }

    func testTheReviewPageHighlightsWholeFilesRemovedLinesAndContext() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        try repo.write("Sources/Store.swift", "/* store\n   continues */\nlet a = 1\n")
        let next = try repo.commit("swift")
        let diff = try review.diff(base: base, head: next)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        let step = ReviewStep(title: "All", explanation: "x", refs: diff.units.map { ReviewRef(unit: $0.key) }, context: [ReviewContext(file: "Sources/Store.swift", start: 3, end: 3, lines: ["let a = 1"])])
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: next, summary: "s", leastCertain: "", notVerified: "", steps: [step], authorID: "lead")]
        let source = ReviewSource.load(guide, version: nil)
        XCTAssertEqual(source.highlights.files["Sources/Store.swift"]?.count, 3)
        XCTAssertTrue(source.highlights.files["Sources/Store.swift"]![1].contains("hljs-comment"), "line 2 is inside the comment")
        XCTAssertNotNil(source.highlights.removed["Sources/Store.swift"]?[1], "removed lines are highlighted from their hunk")
        XCTAssertNotNil(source.highlights.contexts[step.id]?.first?.first)
        let html = ReviewPage.html(ReviewPresentation(guide: guide, source: source), view: .step(step.id), expansion: ReviewExpansion())
        XCTAssertTrue(html.contains("<td class=\"cd\" style=\"--i:8ch\"><span class=\"hljs-comment\">   continues */</span></td>"))
        XCTAssertTrue(html.contains(".hljs-keyword"), "token colors are in the page style")
        _ = head
    }

    /// Review R23-3: the reviewer's `[`×N Markdown payload took seconds to minutes.
    /// The helper is killed at the time limit, the text shows plain, and a new
    /// helper takes the next job.
    func testAPathologicalTextStopsAtTheTimeLimitAndShowsPlain() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        let payload = String(repeating: "[", count: 200_000) + "x <b>"
        let failures = ReviewHighlight.Engine.shared.timeouts
        var start = Date()
        XCTAssertNil(ReviewHighlight.lines([payload], language: "markdown", timeLimit: 1))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)
        XCTAssertEqual(ReviewHighlight.Engine.shared.timeouts, failures + 1)
        XCTAssertNotNil(ReviewHighlight.lines(["let a = 1 // \(UUID())"], language: "swift"), "a fresh helper takes the next job")
        // Through a load, the file's changed line shows as escaped plain text.
        let diff = try ReviewDiff.parse("diff --git a/README.md b/README.md\n--- a/README.md\n+++ b/README.md\n@@ -0,0 +1,2 @@\n+" + payload + "\n+# Title\n")
        start = Date()
        let highlights = ReviewHighlights.make(diff, contents: ["README.md": [payload, "# Title"]])
        XCTAssertLessThan(Date().timeIntervalSince(start), ReviewHighlight.timeLimit * 2 + 1.5)
        XCTAssertNil(highlights.files["README.md"]); XCTAssertNil(highlights.added["README.md"])
        let row = diff.files[0].rows(newLines: [payload, "# Title"])[0]
        XCTAssertTrue(ReviewPage.row(row, path: "README.md", committed: true, focus: true, tag: nil, html: highlights.html(row, path: "README.md")).contains("[[[x &lt;b&gt;</td>"))
    }

    /// RV23-2: the load's deadline covers waiting for a worker. The reviewer's 40
    /// pathological files took 20 s against an 8 s limit; with a 1.5 s limit they
    /// now return within it.
    func testTheLoadDeadlineCoversWaitingForAWorker() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        var text = "", contents: [String: [String]] = [:]
        for n in 0..<40 {
            let payload = String(repeating: "[", count: 200_000) + "x\(n)"
            text += "diff --git a/f\(n).md b/f\(n).md\n--- a/f\(n).md\n+++ b/f\(n).md\n@@ -0,0 +1,1 @@\n+" + payload + "\n"
            contents["f\(n).md"] = [payload]
        }
        let diff = try ReviewDiff.parse(text)
        let start = ReviewHighlight.now
        let highlights = ReviewHighlights.make(diff, contents: contents, loadTimeLimit: 1.5)
        XCTAssertLessThan(ReviewHighlight.now - start, 2.5)
        XCTAssertTrue(highlights.files.isEmpty && highlights.added.isEmpty)
    }

    /// RV23-2: a helper that stops reading its input can't hold a job past its deadline.
    func testAHelperThatStopsReadingCannotHoldAJob() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        let engine = ReviewHighlight.Engine(); defer { engine.shutdown() }
        let helper = try XCTUnwrap(ReviewHighlight.Helper.start(owner: engine))
        // The shell has become jsc once it answers; a stop sent meanwhile can get lost.
        guard case .html = helper.highlight("let x = 1", language: "swift", deadline: ReviewHighlight.now + 30) else { return XCTFail("no answer") }
        kill(helper.pid, SIGSTOP)
        let start = ReviewHighlight.now
        guard case .failed = helper.highlight(String(repeating: "x", count: 900_000), language: "swift", deadline: start + 0.2) else { return XCTFail("a stopped helper can't answer") }
        XCTAssertLessThan(ReviewHighlight.now - start, 1)
        helper.stop()
        XCTAssertTrue(engine.helperPIDs.isEmpty)
    }

    /// RV23-3: shutdown stops a helper deep in a regex without waiting for its
    /// worker, more than once is fine, and no helper starts after it.
    func testShutdownStopsABusyHelper() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        let engine = ReviewHighlight.Engine()
        let returned = expectation(description: "the busy job returns")
        DispatchQueue.global().async {
            XCTAssertNil(ReviewHighlight.lines([String(repeating: "[", count: 200_000) + "x"], language: "markdown", deadline: ReviewHighlight.now + 60, engine: engine))
            returned.fulfill()
        }
        var pids: Set<pid_t> = []
        for _ in 0..<100 where pids.isEmpty { usleep(20_000); pids = engine.helperPIDs }
        usleep(300_000)
        let pid = try XCTUnwrap(pids.first)
        engine.shutdown(); engine.shutdown()
        XCTAssertEqual(kill(pid, 0), -1, "killed and reaped"); XCTAssertEqual(errno, ESRCH)
        wait(for: [returned], timeout: 3)
        XCTAssertNil(ReviewHighlight.lines(["let a = 1"], language: "swift", deadline: ReviewHighlight.now + 2, engine: engine))
        XCTAssertTrue(engine.helperPIDs.isEmpty)
    }

    /// RV23-3: a helper's CPU limit stops a runaway job on its own, as after an app crash.
    func testTheCPULimitStopsARunawayHelper() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        let engine = ReviewHighlight.Engine(); defer { engine.shutdown() }
        let helper = try XCTUnwrap(ReviewHighlight.Helper.start(owner: engine, cpuLimit: 1))
        let start = ReviewHighlight.now
        guard case .failed = helper.highlight(String(repeating: "[", count: 200_000) + "x", language: "markdown", deadline: start + 30) else { return XCTFail("the helper should die") }
        XCTAssertLessThan(ReviewHighlight.now - start, 6, "the kernel stopped it long before the 30 s deadline")
        helper.stop()
    }

    /// Review R23-6: the cache is bounded by bytes, least recently used first, with a cap per entry.
    func testTheCacheIsBoundedByBytes() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        let engine = ReviewHighlight.Engine.shared
        let (total, entry) = (engine.cacheBytes, engine.entryBytes); defer { engine.cacheBytes = total; engine.entryBytes = entry }
        engine.cacheBytes = 3_000_000; engine.entryBytes = 1_000_000
        let run = UUID().uuidString
        func text(_ n: Int) -> [String] { ["// cache \(run) \(n) " + String(repeating: "x", count: 800_000)] }
        XCTAssertNotNil(ReviewHighlight.lines(text(0), language: "swift"))
        for n in 1..<20 {
            XCTAssertNotNil(ReviewHighlight.lines(text(n), language: "swift"))
            _ = ReviewHighlight.lines(text(0), language: "swift")  // used again: stays
        }
        XCTAssertLessThanOrEqual(engine.cachedBytes, 3_000_000)
        let runs = engine.runs
        _ = ReviewHighlight.lines(text(0), language: "swift"); XCTAssertEqual(engine.runs, runs, "the recently used entry is still cached")
        _ = ReviewHighlight.lines(text(1), language: "swift"); XCTAssertEqual(engine.runs, runs + 1, "an old one was evicted")
        // A result over the per-entry cap isn't kept.
        let big = ["// big \(run) " + String(repeating: "y", count: 999_000)]
        engine.entryBytes = 500_000
        _ = ReviewHighlight.lines(big, language: "swift"); _ = ReviewHighlight.lines(big, language: "swift")
        XCTAssertEqual(engine.runs, runs + 3)
    }

    func testEveryBuiltInThemeGetsReadableTokenColors() {
        for theme in WorkspaceTheme.allCases {
            let colors = ReviewPage.syntaxColors(theme)
            XCTAssertEqual(Set(colors.keys), ["keyword", "title", "constant", "string", "builtin", "comment", "tag", "bullet"], theme.title)
            for (role, hex) in colors { XCTAssertGreaterThan(Self.contrast(hex, theme.code), 3, "\(theme.title) \(role)") }
        }
        XCTAssertEqual(ReviewPage.syntaxColors(.monokai)["keyword"], "f92672")
        // On the diff's added and removed lines too, and comments at body-text contrast (#206:
        // Monokai's 75715e comments were 2.05:1 on its added lines).
        for theme in WorkspaceTheme.allCases {
            let colors = ReviewPage.syntaxColors(theme)
            for background in [theme.code, theme.color(.addedLine), theme.color(.removedLine)] {
                for (role, hex) in colors { XCTAssertGreaterThan(Self.contrast(hex, background), 3, "\(theme.title) \(role) on \(background)") }
                XCTAssertGreaterThan(Self.contrast(colors["comment"]!, background), 4.5, "\(theme.title) comment on \(background)")
                XCTAssertGreaterThan(Self.contrast(theme.color(.text), background), 7, "\(theme.title) text on \(background)")
            }
        }
        XCTAssertTrue(ReviewPage.style(.monokai).contains("tr.add td.cd,tr.add td.sg{background:#2e361e}"))
        // A theme without the roles gets the colors it had before them.
        var plain = WorkspaceTheme.monokai; plain.roles = nil
        XCTAssertEqual(plain.color(.addedLine), WorkspaceTheme.mix(plain.color(.success), plain.background, 0.16))
        XCTAssertEqual(ReviewPage.syntaxColors(plain)["comment"], "75715e", "a palette theme's comments are its bright black")
        XCTAssertEqual(ReviewPage.syntaxColors(.classic)["comment"], WorkspaceTheme.classic.color(.secondaryText))
        var light = WorkspaceTheme.classic; light.code = "ffffff"; light.background = "f6f8fa"; light.foreground = "1f2328"; light.roles = nil
        XCTAssertEqual(ReviewPage.syntaxColors(light)["keyword"], "cf222e")
        for (role, hex) in ReviewPage.syntaxColors(light) { XCTAssertGreaterThan(Self.contrast(hex, light.code), 3, "light \(role)") }
    }
    static func contrast(_ a: String, _ b: String) -> Double {
        func luminance(_ hex: String) -> Double {
            let v = UInt32(hex, radix: 16) ?? 0
            return [16, 8, 0].map { shift -> Double in let c = Double((v >> UInt32(shift)) & 255) / 255; return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
                .enumerated().map { [0.2126, 0.7152, 0.0722][$0.offset] * $0.element }.reduce(0, +)
        }
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// Timing on a real diff; set YMUX_REVIEW_TIMING=<repo>:<base>..<head> to run.
    func testTimingOnARealDiff() throws {
        guard let spec = ProcessInfo.processInfo.environment["YMUX_REVIEW_TIMING"], let colon = spec.lastIndex(of: ":") else { throw XCTSkip("set YMUX_REVIEW_TIMING") }
        let range = spec[spec.index(after: colon)...].components(separatedBy: "..")
        let repo = try ReviewRepository.open(String(spec[..<colon]))
        let base = try repo.commit(range[0]), head = try repo.commit(range[1])
        let diff = try repo.diff(base: base, head: head)
        let paths = diff.files.filter { !$0.binary && $0.status != .deleted }.map(\.path)
        let files = try repo.files(paths.map { (head, $0) })
        var contents: [String: [String]] = [:]
        for path in paths { contents[path] = files[head + ":" + path] }
        let lines = contents.values.reduce(0) { $0 + $1.count }
        var start = Date()
        let cold = ReviewHighlights.make(diff, contents: contents)
        let first = Date().timeIntervalSince(start)
        start = Date()
        _ = ReviewHighlights.make(diff, contents: contents)
        let cached = Date().timeIntervalSince(start)
        var guide = ReviewGuide(goalID: "g", worktree: repo.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: [ReviewStep(title: "All", explanation: "x", refs: diff.units.map { ReviewRef(unit: $0.key) })], authorID: "lead")]
        var source = ReviewSource(guideID: guide.id, version: 1, isLatest: false, worktree: repo.path, head: head)
        source.diff = diff; source.contents = contents; source.highlights = cold
        start = Date()
        let page = ReviewPage.html(ReviewPresentation(guide: guide, source: source), view: .all, expansion: ReviewExpansion())
        let render = Date().timeIntervalSince(start)
        source.highlights = ReviewHighlights()
        start = Date()
        let plain = ReviewPage.html(ReviewPresentation(guide: guide, source: source), view: .all, expansion: ReviewExpansion())
        let plainRender = Date().timeIntervalSince(start)
        print(String(format: "TIMING files=%d highlighted=%d lines=%d +%d -%d first=%.3fs cached=%.3fs allFilesRender=%.3fs (plain %.3fs) html=%dKB (plain %dKB)",
                     diff.files.count, cold.files.count + cold.added.count, lines, diff.addedCount, diff.removedCount, first, cached, render, plainRender, page.utf8.count / 1024, plain.utf8.count / 1024))
    }

    /// #222: Java types, calls and constants are marked; strings, comments and
    /// annotations stay as highlight.js made them; other languages are unchanged.
    func testJavaMarksTypesCallsAndConstantsInCodeOnly() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ReviewHighlight.Helper.executable), "no jsc")
        let lines = try XCTUnwrap(ReviewHighlight.lines([
            "public Optional<Order> findLatest(String id, boolean drafts) throws IOException {",
            "    List<Order> orders = repository.findByCustomer(id); // List<Order> find(x)",
            "    if (order.getStatus() == OrderStatus.DRAFT) log.info(\"Order find(x) DRAFT\");",
            "    return orders.stream().max(Comparator.comparing(Order::getCreatedAt));",
            "}",
        ], language: "java"))
        func marked(_ line: Int, _ kind: String, _ word: String) -> Bool { lines[line].contains("<span class=\"\(kind)\">\(word)</span>") }
        let type = "hljs-title class_", call = "hljs-title function_ invoke__", constant = "hljs-variable constant_"
        for word in ["Optional", "Order", "String", "IOException"] { XCTAssertTrue(marked(0, type, word), word + ": " + lines[0]) }
        XCTAssertTrue(marked(0, "hljs-type", "boolean")); XCTAssertTrue(marked(0, "hljs-title function_", "findLatest"), "the declaration keeps its title")
        XCTAssertTrue(marked(1, type, "List")); XCTAssertTrue(marked(1, call, "findByCustomer"))
        XCTAssertTrue(lines[1].contains("<span class=\"hljs-comment\">// List&lt;Order&gt; find(x)</span>"), "a comment isn't touched: " + lines[1])
        XCTAssertTrue(marked(2, call, "getStatus")); XCTAssertTrue(marked(2, type, "OrderStatus")); XCTAssertTrue(marked(2, constant, "DRAFT"))
        XCTAssertTrue(marked(2, "hljs-keyword", "if"), "keywords stay keywords")
        XCTAssertTrue(lines[2].contains("<span class=\"hljs-string\">&quot;Order find(x) DRAFT&quot;</span>"), "a string isn't touched: " + lines[2])
        XCTAssertTrue(marked(3, call, "comparing")); XCTAssertTrue(marked(3, call, "getCreatedAt"), "a method reference")
        XCTAssertFalse(lines[0].contains(">id<") && lines[0].contains("class_\">id"), "lowercase names stay plain")
        // Other languages aren't changed.
        let swift = try XCTUnwrap(ReviewHighlight.lines(["let order = Order.make(DRAFT)"], language: "swift"))
        XCTAssertFalse(swift[0].contains("invoke__") || swift[0].contains("constant_"), swift[0])
    }
}
