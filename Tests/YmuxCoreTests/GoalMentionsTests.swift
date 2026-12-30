import Observation
import XCTest
@testable import YmuxCore
import YmuxProtocol
#if canImport(WebKit)
import WebKit
#endif

/// Goal links and bare goal IDs shown as the goal they mean (#478).
@MainActor final class GoalMentionsTests: XCTestCase {
    private let sync = "5EEDF00D-4D1E-4F0A-9B0E-0A1B2C3D4E5F", tls = "739BEF11-F64A-4C45-87D9-5DB51037A634", missing = "0BADCAFE-1111-4222-8333-444455556666"
    private func coordinator(_ goals: [(String, String)]) throws -> Coordinator {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        let lead = Session(projectID: "/p", title: "Lead", workspace: "/p", manager: true)
        c.state.sessions = [lead]
        c.state.goals = goals.map { var goal = Goal(managerID: lead.id, title: $0.1); goal.id = $0.0; return goal }
        return c
    }
    private func sources(_ mac: Coordinator, _ devbox: Coordinator, offline: Bool = false) -> [GoalMentions.Source] {
        [.init(hostID: nil, name: "This Mac", view: mac.view), .init(hostID: "b", name: "devbox", view: devbox.view, offline: offline)]
    }

    func testResolvesAcrossHostsAndNamesOnlyAnotherHost() throws {
        let mac = try coordinator([(sync, "Fix the sync")]), devbox = try coordinator([(tls, "Upgrade TLS")])
        devbox.state.goals![0].workState = "human"; devbox.state.goals![0].humanActions = ["Approve"]
        let refs = [sync, "5eedf00d", tls.lowercased(), missing]
        let onMac = GoalMentions.resolve(refs, page: nil, sources: sources(mac, devbox))
        XCTAssertEqual(onMac[sync], GoalMention(goalID: sync, title: "Fix the sync", status: .idle))
        XCTAssertEqual(onMac["5eedf00d"]?.goalID, sync, "8 characters, in any case")
        XCTAssertEqual(onMac[tls.lowercased()], GoalMention(goalID: tls, title: "Upgrade TLS", status: .needsYou, host: "devbox"))
        XCTAssertNil(onMac[missing])
        // On the remote goal's page, its own host goes without saying and this Mac's is named.
        let onDevbox = GoalMentions.resolve(refs, page: "b", sources: sources(mac, devbox, offline: true))
        XCTAssertEqual(onDevbox[sync]?.host, "This Mac"); XCTAssertEqual(onDevbox[sync]?.offline, false)
        XCTAssertNil(onDevbox[tls.lowercased()]?.host)
        XCTAssertEqual(onDevbox[tls.lowercased()]?.offline, true); XCTAssertEqual(onDevbox[tls.lowercased()]?.title, "Upgrade TLS", "what ymux last knew")
        XCTAssertTrue(try XCTUnwrap(GoalMentions.missingNote(sources(mac, devbox, offline: true))).contains("devbox"))
        XCTAssertNil(GoalMentions.missingNote(sources(mac, devbox)))
    }

    func testAPrefixMustMeanOneGoalAndAMovedCopyYields() throws {
        let mac = try coordinator([(sync, "Fix the sync")]), devbox = try coordinator([("5EEDF00D-0000-4000-8000-000000000000", "Another"), (tls, "Upgrade TLS")])
        XCTAssertNil(GoalMentions.resolve(["5EEDF00D"], page: nil, sources: sources(mac, devbox))["5EEDF00D"], "two goals start with it")
        XCTAssertEqual(GoalMentions.resolve([sync], page: nil, sources: sources(mac, devbox))[sync]?.title, "Fix the sync")
        // The same goal on two hosts is one goal: this Mac's copy, unless it moved to the other host.
        var copy = mac.state.goals![0]; copy.title = "On devbox"
        devbox.state.goals = [copy]
        XCTAssertEqual(GoalMentions.resolve(["5EEDF00D"], page: nil, sources: sources(mac, devbox))["5EEDF00D"]?.title, "Fix the sync")
        mac.state.goals![0].move = GoalMoveMark(moveID: "m", stage: .moved, peerName: "devbox", peerHostID: "b", since: Date())
        XCTAssertEqual(GoalMentions.resolve(["5EEDF00D"], page: nil, sources: sources(mac, devbox))["5EEDF00D"]?.title, "On devbox")
    }

    func testStatusesFollowTheSidebar() throws {
        let mac = try coordinator([(sync, "A"), (tls, "B")])
        func status(_ id: String) -> GoalMention.Status? { GoalMentions.resolve([id], page: nil, sources: [.init(hostID: nil, name: "This Mac", view: mac.view)])[id]?.status }
        mac.state.goals![0].status = "done"; XCTAssertEqual(status(sync), .done)
        mac.state.goals![1].status = "snoozed"; XCTAssertEqual(status(tls), .snoozed)
        for phase in GoalPhase.allCases { XCTAssertEqual(phase.mentionStatus.title, phase.title) }
    }

    /// Only a change of a mentioned goal's title or status tells the page.
    func testOnlyTheMentionedGoalsTitleOrStatusNotifies() throws {
        let mac = try coordinator([(sync, "Fix the sync"), (tls, "Upgrade TLS")])
        let tracking = try XCTUnwrap(mac.view.tracking)
        func changed(_ edit: () -> Void) -> Bool {
            var told = false
            withObservationTracking { _ = GoalMentions.resolve([sync, missing], page: nil, sources: [.init(hostID: nil, name: "This Mac", view: mac.view)]) } onChange: { told = true }
            edit(); tracking.publish()
            return told
        }
        XCTAssertFalse(changed { mac.state.goals![1].title = "Renamed" }, "another goal")
        XCTAssertFalse(changed { mac.state.goals![0].detail = "More" }, "not its title or status")
        XCTAssertFalse(changed { mac.state.sessions[0].lastOutcome = "x" })
        XCTAssertTrue(changed { mac.state.goals![0].title = "Fix the sync and the cache" })
        XCTAssertTrue(changed { mac.state.goals![0].status = "done" })
        XCTAssertTrue(changed { mac.state.goals![1].id = missing }, "a goal that arrives")
    }

    /// Every result an agent reads another goal from has the link to paste, and its instructions say to use it.
    func testToolsReturnALinkToPaste() async throws {
        let c = try coordinator([(sync, "Fix [beta] sync"), (tls, "Upgrade TLS")])
        c.state.sessions[0].threadID = "front"
        let manager = c.state.sessions[0]
        func call(_ tool: String, _ args: Object) async throws -> Object {
            let response = await c.executeTool(id: tool, params: ["threadId": "front", "callId": UUID().uuidString, "tool": tool, "arguments": args])
            let text = string(((response["contentItems"] as? [Object]) ?? []).first?["text"])
            XCTAssertEqual(response["success"] as? Bool, true, text)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, text)
        }
        let link = "[Fix &#91;beta&#93; sync](ymux://goal?id=\(sync))"
        let listed = try await call("ymux_list_goals", [:])
        XCTAssertEqual((listed["goals"] as? [Object])?.map { string($0["goal_link"]) }, [link, "[Upgrade TLS](ymux://goal?id=\(tls))"])
        let read = try await call("ymux_read_goal", ["goal_id": sync]); XCTAssertEqual(read["goal_link"] as? String, link)
        let made = try await call("ymux_update_goal", ["title": "New one", "description": "Do it."])
        let id = string(made["id"])
        XCTAssertEqual(made["goal_link"] as? String, "[New one](ymux://goal?id=\(id))")
        let updated = try await call("ymux_update_goal", ["goal_id": id, "expected_revision": made["revision"] as Any, "title": "Newer"])
        XCTAssertNil(updated["goal_link"], "an ordinary update stays short")
        XCTAssertEqual(manager.id, c.state.sessions[0].id)
        // The pasted link is the goal: its label is only what it was called then.
        XCTAssertEqual(GoalReference.plainLinks(link), "Fix [beta] sync")
    }
    /// Whatever a title has, its link is one link whose label is the title, also beside math (#317).
    func testALinkSurvivesItsTitle() throws {
        #if canImport(Darwin)
        let tex = MathRenderer(id: "goal-link-test", stylesheet: "", fontSource: "") { tex, _ in "<math>" + tex + "</math>" }
        #endif
        for title in ["Fix (beta) sync", "[WIP] a](b) *c* _d_", "`x` <b> & $5 | $6 ~~y~~", "back\\slash \\(z\\)", "two\nlines https://x.dev/a_b", "修复（同步）。"] {
            #if canImport(Darwin)  // Linux renders no Markdown.
            let html = LedgerMath.$override.withValue(tex) { LedgerMarkdown.render("See " + GoalReference.markdownLink(title: title, id: sync) + ".") }
            XCTAssertEqual(GoalMentionHTML.references(in: html), [sync], title)
            XCTAssertTrue(html.contains("data-l=\"" + LedgerMarkdown.escape(title.replacingOccurrences(of: "\n", with: " ")) + "\""), html)
            #endif
            XCTAssertEqual(GoalReference.plainLinks(GoalReference.markdownLink(title: title, id: sync)), title.replacingOccurrences(of: "\n", with: " "))
        }
    }
    func testLeadsAndTheGoalManagerAreToldToLinkGoals() {
        for text in [Coordinator.goalOwnerInstructions(topics: true, guide: true, choices: true), Coordinator.managerInstructions(topics: true, guide: true), Coordinator.managerInstructions(topics: false, guide: false)] {
            XCTAssertEqual(text.components(separatedBy: Coordinator.goalLinkInstruction).count, 2)
        }
        XCTAssertLessThan(Coordinator.goalLinkInstruction.count, 260)
    }

    func testNotificationsNameTheGoalInWords() throws {
        var goal = Goal(managerID: "m", title: "Nightly")
        goal.background = true
        let entry = GoalLedgerEntry(author: "ymux", authorID: "ymux", kind: BackgroundProblem.entryKind, body: "Waits for [Fix the sync](ymux://goal?id=\(sync)).")
        XCTAssertEqual(GoalNotification(goal: goal, entry: entry, background: true)?.body, "Waits for Fix the sync.")
    }

    #if canImport(Darwin)
    func testTheRenderedPageNamesNoGoalUntilItsFilled() {
        let html = LedgerMarkdown.render("See [the <b>fix</b>](ymux://goal?id=\(sync)), `5EEDF00D`, 739BEF11 and 0BADCAFE.\n\n```\n\(sync)\n```\n\n[x](ymux://goal?id=a&b=c)")
        XCTAssertEqual(GoalMentionHTML.references(in: html), [sync, "5EEDF00D", "739BEF11", "0BADCAFE"], "not the code block's, nor an invalid link's")
        let filled = GoalMentionHTML.fill(html, [sync: GoalMention(goalID: sync, title: "<script>alert(1)</script> & \"co\"", status: .done, host: "<i>h</i>"),
                                                 "5EEDF00D": GoalMention(goalID: sync, title: "Fix", status: .working)])
        XCTAssertFalse(filled.contains("<script>")); XCTAssertFalse(filled.contains("<i>"))
        XCTAssertTrue(filled.contains("&lt;script&gt;alert(1)&lt;/script&gt; &amp; &quot;co&quot;"))
        XCTAssertTrue(filled.contains("href=\"ymux://goal?id=\(sync)\" title="), "a bare ID links to the whole ID")
        XCTAssertFalse(filled.contains("<code>5EEDF00D</code>"))
        XCTAssertTrue(filled.contains("data-g=\"0BADCAFE\">0BADCAFE</a>"), "an ID nobody has stays as written")
        XCTAssertTrue(filled.contains("<pre><code>\(sync)</code></pre>"))
        // A link to a goal nobody has says so, by its ID.
        let lost = GoalMentionHTML.fill(LedgerMarkdown.render("[Old](ymux://goal?id=\(missing))"), [:], missing: "devbox is offline.")
        XCTAssertTrue(lost.contains("<span class=\"gt\">0BADCAFE</span>")); XCTAssertTrue(lost.contains("not\u{00A0}found")); XCTAssertTrue(lost.contains("devbox is offline."))
        // A goal link pasted without Markdown is a link too; text can't forge a placeholder.
        XCTAssertEqual(GoalMentionHTML.references(in: LedgerMarkdown.render("目标 ymux://goal?id=\(sync)。")), [sync])
        XCTAssertEqual(GoalMentionHTML.references(in: LedgerMarkdown.render("<a class=\"goal-ref\" data-g=\"X\">y</a>")), [])
        XCTAssertEqual(LedgerMarkdown.render("**5EEDF00D**"), "<p><strong><a class=\"goal-ref\" data-g=\"5EEDF00D\">5EEDF00D</a></strong></p>")
    }
    func testMessageLinksKeepTheirEntryInRawAndFilledMarkdown() throws {
        let url = try XCTUnwrap(GoalReference.url(sync, entryID: tls))
        let link = GoalReference.markdownLink(title: "[Beta] $x$ *a* \\(y\\)", id: sync, entryID: tls)
        let tex = MathRenderer(id: "message-link", stylesheet: "", fontSource: "") { tex, _ in "<math>" + tex + "</math>" }
        for source in [link, url.absoluteString, "<\(url)>"] {
            let raw = LedgerMath.$override.withValue(tex) { LedgerMarkdown.render("See " + source + "。") }
            XCTAssertFalse(raw.contains("<math>"), raw)
            XCTAssertEqual(GoalMentionHTML.references(in: raw), [sync])
            let html = GoalMentionHTML.fill(raw, [sync: .init(goalID: sync, title: "New", status: .idle, host: "devbox")])
            XCTAssertTrue(html.contains("href=\"ymux://goal?id=\(sync)&amp;entry=\(tls)\""), html)
            XCTAssertTrue(html.contains(">New · message</span>"), html)
            XCTAssertTrue(html.contains("devbox"), html)
        }
    }
    func testAReviewsCodeLinkComesFirst() {
        let links = LedgerMarkdown.CodeLinks(link: { _ in nil }, code: { $0 == "5EEDF00D" ? "ymux-review://goto?x=1" : nil })
        let html = LedgerMarkdown.$codeLinks.withValue(links) { LedgerMarkdown.render("`5EEDF00D` and 739BEF11") }
        XCTAssertTrue(html.contains("codelink")); XCTAssertEqual(GoalMentionHTML.references(in: html), ["739BEF11"])
    }
    #endif

    #if canImport(WebKit)
    private final class Loaded: NSObject, WKNavigationDelegate {
        var done: (() -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?(); done = nil }
    }
    /// In a web view set up as the discussion's: only the chips it's about change, in place.
    func testAnUpdateKeepsTheReadersPlaceAndSelection() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration), loaded = Loaded()
        web.navigationDelegate = loaded
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = web; window.orderBack(nil)
        defer { window.close() }
        let body = LedgerMarkdown.render("Goal [sync](ymux://goal?id=\(sync)&entry=\(missing)) and 739BEF11\n" + (0..<30).map { "Line \($0)" }.joined(separator: "\n"))
        var shown = [sync: GoalMention(goalID: sync, title: "Short", status: .idle)]
        let page = LedgerMarkdown.document("<main id=\"thread\">" + GoalMentionHTML.fill(body, shown) + "</main>")
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in loaded.done = { c.resume() }; web.loadHTMLString(page, baseURL: nil) }
        func text(_ script: String) async throws -> String { try await web.evaluateJavaScript(script) as? String ?? "" }
        func number(_ script: String) async throws -> Double { (try await web.evaluateJavaScript(script) as? NSNumber)?.doubleValue ?? .nan }
        let chip = "document.querySelector('a[data-g=\"\(sync)\"]')", line = "[...document.querySelectorAll('p')].find(p=>p.textContent==='Line 20')"
        _ = try await web.evaluateJavaScript("window.kept=\(chip);window.scrollTo(0,\(line).offsetTop);const r=document.createRange();r.selectNodeContents(\(line));getSelection().addRange(r);0")
        let before = try await number("\(line).getBoundingClientRect().top"), height = try await number("document.body.scrollHeight")

        shown[sync] = GoalMention(goalID: sync, title: String(repeating: "a much longer title ", count: 4), status: .needsYou, host: "devbox")
        let edited = try await number(GoalMentionHTML.updateScript([sync: shown[sync]!, "739BEF11": GoalMention(goalID: tls, title: "<b>TLS</b>", status: .done)]))
        XCTAssertEqual(edited, 2)
        let after = try await number("\(line).getBoundingClientRect().top"), grown = try await number("document.body.scrollHeight")
        XCTAssertGreaterThan(grown, height, "the longer title wraps"); XCTAssertEqual(after, before, accuracy: 1, "the line being read stays put")
        let selection = try await text("getSelection().toString()"); XCTAssertEqual(selection, "Line 20")
        let same = try await web.evaluateJavaScript("window.kept===\(chip)") as? Bool; XCTAssertEqual(same, true, "the link itself stays, so a click on it isn't lost")
        // The patched page is what the same state renders from scratch.
        let live = try await text("document.querySelector('p').textContent")
        let fresh = try await text("(()=>{const t=document.createElement('template');t.innerHTML=\(String(data: JSONEncoder().encode(GoalMentionHTML.fill(body, [sync: shown[sync]!, "739BEF11": GoalMention(goalID: tls, title: "<b>TLS</b>", status: .done)])), encoding: .utf8)!);return t.content.querySelector('p').textContent})()")
        XCTAssertEqual(live, fresh); XCTAssertTrue(live.contains("<b>TLS</b>"), live)
        let tip = try await text("\(chip).title"); XCTAssertTrue(tip.contains("Written as “sync”"), tip)
        let updatedLink = try await text("\(chip).href")
        XCTAssertEqual(updatedLink, "ymux://goal?id=\(sync)&entry=\(missing)")
        XCTAssertTrue(live.contains(" · message"))
        // Goals that go: an ID is text again, a link says so.
        _ = try await web.evaluateJavaScript(GoalMentionHTML.updateScript([sync: nil, "739BEF11": nil]))
        let gone = try await text("document.querySelector('p').textContent")
        XCTAssertEqual(gone.replacingOccurrences(of: "\u{00A0}", with: " "), "Goal 5EEDF00D · message · not found and 739BEF11")
        let href = try await text("document.querySelector('a[data-g=\"739BEF11\"]').getAttribute('href')||'none'"); XCTAssertEqual(href, "none")
    }
    #endif
}
