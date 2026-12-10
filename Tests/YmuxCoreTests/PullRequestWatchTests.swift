import XCTest
@testable import YmuxCore

/// #257: a wait on a GitHub pull request that ymux polls with `gh`, waking the
/// lead only when the lines change. Fixture GraphQL responses and a fake `gh`;
/// nothing here reaches the network.
final class PullRequestWatchTests: XCTestCase {
    let pr = PullRequest(URL(string: "https://github.com/o/r/pull/7")!)!

    // MARK: Fixtures

    static func author(_ login: String, bot: Bool = false) -> Object { ["login": login, "__typename": bot ? "Bot" : "User"] }
    static func page(_ nodes: [Object], next: String? = nil) -> Object {
        ["pageInfo": ["hasNextPage": next != nil, "endCursor": next as Any? ?? NSNull()], "nodes": nodes]
    }
    static func review(_ id: Int, _ login: String, _ state: String) -> Object {
        ["databaseId": id, "state": state, "url": "https://github.com/o/r/pull/7#pullrequestreview-\(id)", "author": author(login)]
    }
    static func comment(_ id: Int, _ login: String, bot: Bool = false) -> Object {
        ["databaseId": id, "url": "https://github.com/o/r/pull/7#issuecomment-\(id)", "author": author(login, bot: bot)]
    }
    static func threadComment(_ id: Int, _ login: String, replyTo: Int? = nil, pending: Bool = false) -> Object {
        ["databaseId": id, "state": pending ? "PENDING" : "SUBMITTED", "url": "https://github.com/o/r/pull/7#discussion_r\(id)",
         "replyTo": replyTo.map { ["databaseId": $0] as Object } as Any? ?? NSNull(), "author": author(login)]
    }
    static func commit(_ oid: String, name: String, login: String?, ci: String?) -> Object {
        ["commit": ["oid": oid, "author": ["name": name, "user": login.map { ["login": $0] as Object } as Any? ?? NSNull()],
                    "statusCheckRollup": ci.map { ["state": $0] as Object } as Any? ?? NSNull()]]
    }
    static func statusContext(_ context: String, _ state: String) -> Object {
        ["context": context, "state": state]
    }
    static func checkRun(_ name: String, status: String = "COMPLETED", conclusion: String? = nil) -> Object {
        ["name": name, "status": status, "conclusion": conclusion as Any? ?? NSNull()]
    }
    static func ciResponse(_ contexts: [Object], state: String = "PENDING", next: String? = nil) -> Data {
        var node = commit("head", name: "Alice", login: "alice", ci: state)
        var head = object(node["commit"])
        head["id"] = "commit-id"
        head["statusCheckRollup"] = ["state": state, "contexts": page(contexts, next: next)]
        node["commit"] = head
        return wrap(["state": "OPEN", "commits": ["nodes": [node]], "head": ["nodes": [node]]])
    }
    static func wrap(_ pullRequest: Object) -> Data {
        try! JSONSerialization.data(withJSONObject: ["data": ["repository": ["pullRequest": pullRequest]]])
    }
    /// A pull request whose reviews, review threads and one thread's comments take two pages each.
    static var responses: [String: Data] {
        let main: Object = [
            "state": "OPEN", "isDraft": false, "reviewDecision": "CHANGES_REQUESTED",
            "commits": ["nodes": [commit("aaaaaaa1111", name: "Alice A", login: "alice", ci: "SUCCESS"),
                                  commit("bbbbbbb2222", name: "Me", login: "me", ci: "EXPECTED")]],
            "reviews": page([review(30, "bob", "CHANGES_REQUESTED"), review(10, "bob", "PENDING")], next: "R1"),
            "comments": page([comment(50, "svc-deploy"), comment(40, "dependabot", bot: true), comment(45, "Me"), comment(60, "dave")]),
            "reviewThreads": page([["id": "TH1", "isResolved": true, "resolvedBy": author("bob"),
                                    "comments": page([threadComment(100, "bob")], next: "C1")]], next: "T1"),
        ]
        return [
            "main": wrap(main),
            "reviews:R1": wrap(["reviews": page([review(20, "carol", "COMMENTED"), review(25, "me", "APPROVED")])]),
            "reviewThreads:T1": wrap(["reviewThreads": page([
                ["id": "TH2", "isResolved": true, "resolvedBy": author("me"), "comments": page([threadComment(200, "carol")])],
            ])]),
            "node:TH1:C1": try! JSONSerialization.data(withJSONObject: ["data": ["node": ["comments": page([threadComment(101, "alice", replyTo: 100), threadComment(102, "alice", pending: true)])]]]),
        ]
    }
    /// Answers `gh api graphql` arguments from `responses`, recording each call.
    final class FakeGraphQL {
        var calls: [[String]] = []
        var responses = PullRequestWatchTests.responses
        func run(_ args: [String]) throws -> Data {
            calls.append(args)
            let query = args.first { $0.hasPrefix("query=") }.map { String($0.dropFirst(6)) } ?? ""
            let value = { (name: String) in args.firstIndex(of: "-f").flatMap { _ in args.first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) } } }
            let key: String
            if query == PullRequestQuery.main { key = "main" }
            else if query == PullRequestQuery.threadComments { key = "node:\(value("id") ?? ""):\(value("after") ?? "")" }
            else if query == PullRequestQuery.checks { key = "checks:\(value("id") ?? ""):\(value("after") ?? "")" }
            else if query == PullRequestQuery.reviews { key = "reviews:\(value("after") ?? "")" }
            else if query == PullRequestQuery.comments { key = "comments:\(value("after") ?? "")" }
            else if query == PullRequestQuery.threads { key = "reviewThreads:\(value("after") ?? "")" }
            else { throw YmuxError.message("unexpected query") }
            guard let data = responses[key] else { throw YmuxError.message("no fixture for " + key) }
            return data
        }
    }
    func snapshot() throws -> (PullRequestSnapshot, FakeGraphQL) {
        let fake = FakeGraphQL()
        return (try PullRequestQuery.fetch(pr, run: fake.run), fake)
    }
    let all = Set(PullRequestWatch.kinds)

    // MARK: Lines

    func testFixtureResponsesBecomeLinesWithFiltersPendingItemsAndPagination() throws {
        let (s, fake) = try snapshot()
        let lines = PullRequestLines.lines(s, pr: pr, filters: .init(wakeOn: all, ignoreAuthors: ["svc-*"], ignoreBots: true, ownLogin: "me"))
        XCTAssertEqual(lines, [
            "pr github.com/o/r#7",
            "state OPEN",
            "draft false",
            "review_decision CHANGES_REQUESTED",
            "review 20 carol COMMENTED https://github.com/o/r/pull/7#pullrequestreview-20",
            "review 30 bob CHANGES_REQUESTED https://github.com/o/r/pull/7#pullrequestreview-30",
            "comment 60 dave issue https://github.com/o/r/pull/7#issuecomment-60",
            "comment 100 bob thread https://github.com/o/r/pull/7#discussion_r100",
            "comment 101 alice thread reply_to=100 https://github.com/o/r/pull/7#discussion_r101",
            "comment 200 carol thread https://github.com/o/r/pull/7#discussion_r200",
            "resolved 100 bob",
            // The newest commit is the user's own; the push line stays on the newest kept one.
            "push aaaaaaa alice",
            "ci pending",
        ])
        // One main query and one page for each connection that had more.
        XCTAssertEqual(fake.calls.count, 4)
        for call in fake.calls {
            XCTAssertEqual(Array(call.prefix(4)), ["api", "graphql", "--hostname", "github.com"])
            let query = String(call[5].dropFirst(6))
            XCTAssertTrue(PullRequestQuery.all.contains(query), "Only the fixed queries are sent")
            XCTAssertFalse(query.lowercased().contains("mutation"))
            // Only the checked PR number and the explicit feature flag go through -F, never strings.
            for (index, arg) in call.enumerated() where arg == "-F" {
                let field = call[index + 1]
                XCTAssertTrue(field.hasPrefix("number=") || field == "includeCheckContexts=false")
            }
        }
        XCTAssertTrue(fake.calls[0].contains("owner=o") && fake.calls[0].contains("name=r") && fake.calls[0].contains("number=7"))
        XCTAssertEqual(Array(fake.calls[0].suffix(2)), ["-F", "includeCheckContexts=false"])
        // No line holds text other people wrote: the queries don't ask for it, so an edit changes nothing.
        XCTAssertFalse(PullRequestQuery.all.contains { $0.contains("body") || $0.contains("title") })
    }

    func testFilteredCIUsesFailureBeforePendingAndAcceptsNeutralOrSkipped() throws {
        let fake = FakeGraphQL()
        let ordinary = [
            Self.statusContext("docs/changelog", "PENDING"),
            Self.checkRun("policy-bot: develop", conclusion: "ACTION_REQUIRED"),
            Self.checkRun("test [1]", conclusion: "FAILURE"),
            Self.statusContext("CircleCI/test", "SUCCESS"),
            Self.checkRun("CodeQL results", conclusion: "NEUTRAL"),
            Self.checkRun("CodeQL analysis", conclusion: "SKIPPED"),
        ]
        let filters = PullRequestLines.Filters(wakeOn: ["ci"], ignoreAuthors: [], ignoreBots: false, ownLogin: nil,
                                               ignoreChecks: ["docs/changelog", "policy-bot*", "test [1]"])
        func observe(_ extra: [Object]) throws -> (lines: [String], pendingChecks: [String]?) {
            fake.responses["main"] = Self.ciResponse(ordinary + extra, state: "ERROR")
            let snapshot = try PullRequestQuery.fetch(pr, includeCheckContexts: true, run: fake.run)
            return PullRequestLines.observation(snapshot, pr: pr, filters: filters)
        }
        XCTAssertEqual(try observe([]).lines.last, "ci success")
        let pending = [Self.checkRun("A queued job", status: "QUEUED"), Self.statusContext("expected", "EXPECTED")]
        XCTAssertEqual(try observe(pending).lines.last, "ci pending")
        XCTAssertEqual(try observe(pending).pendingChecks, ["A queued job", "expected"])
        for conclusion in ["ACTION_REQUIRED", "TIMED_OUT", "CANCELLED", "FAILURE", "STARTUP_FAILURE", "STALE"] {
            let failure = try observe(pending + [Self.checkRun("real job", conclusion: conclusion)])
            XCTAssertEqual(failure.lines.last, "ci failure", conclusion)
            XCTAssertNil(failure.pendingChecks)
        }
        XCTAssertEqual(try observe(pending + [Self.statusContext("real job", "ERROR")]).lines.last, "ci failure")
        XCTAssertEqual(try observe(pending + [Self.statusContext("real job", "FAILURE")]).lines.last, "ci failure")
        let snapshot = try PullRequestQuery.fetch(pr, includeCheckContexts: true, run: fake.run)
        let unfiltered = PullRequestLines.Filters(wakeOn: ["ci"], ignoreAuthors: [], ignoreBots: false, ownLogin: nil)
        XCTAssertEqual(PullRequestLines.lines(snapshot, pr: pr, filters: unfiltered).last, "ci error")
    }

    func testCheckContextsPaginateOnTheSameHeadCommit() throws {
        let fake = FakeGraphQL()
        let first = [Self.statusContext("docs/changelog", "PENDING")]
            + (1..<100).map { Self.checkRun("job \($0)", conclusion: "SUCCESS") }
        fake.responses["main"] = Self.ciResponse(first, next: "cursor/1")
        func more(_ contexts: [Object], next: String? = nil) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["data": ["node": ["statusCheckRollup": ["contexts": Self.page(contexts, next: next)]]]])
        }
        fake.responses["checks:commit-id:cursor/1"] = try more([Self.checkRun("job 100", conclusion: "NEUTRAL")], next: "cursor/2")
        fake.responses["checks:commit-id:cursor/2"] = try more([Self.checkRun("job 101", status: "IN_PROGRESS")])
        let snapshot = try PullRequestQuery.fetch(pr, includeCheckContexts: true, run: fake.run)
        let filters = PullRequestLines.Filters(wakeOn: ["ci"], ignoreAuthors: [], ignoreBots: false, ownLogin: nil, ignoreChecks: ["docs/changelog"])
        let observation = PullRequestLines.observation(snapshot, pr: pr, filters: filters)
        XCTAssertEqual(observation.lines.last, "ci pending")
        XCTAssertEqual(observation.pendingChecks, ["job 101"])
        XCTAssertEqual(fake.calls.count, 3)
        XCTAssertEqual(Array(fake.calls[0].suffix(2)), ["-F", "includeCheckContexts=true"])
        XCTAssertEqual(Array(fake.calls[1].suffix(4)), ["-f", "id=commit-id", "-f", "after=cursor/1"])
        XCTAssertEqual(Array(fake.calls[2].suffix(4)), ["-f", "id=commit-id", "-f", "after=cursor/2"])
    }

    func testDefaultsAndOtherFilters() throws {
        let (s, _) = try snapshot()
        // Without ignore_bots or patterns, bots and service accounts count; the user's own activity never does.
        let open = PullRequestLines.lines(s, pr: pr, filters: .init(wakeOn: Set(PullRequestWatch.defaultKinds), ignoreAuthors: [], ignoreBots: false, ownLogin: "me"))
        XCTAssertTrue(open.contains("comment 40 dependabot issue https://github.com/o/r/pull/7#issuecomment-40"))
        XCTAssertTrue(open.contains("comment 50 svc-deploy issue https://github.com/o/r/pull/7#issuecomment-50"))
        XCTAssertFalse(open.contains { $0.contains(" me ") || $0.hasSuffix(" me") || $0.contains("comment 45") })
        XCTAssertFalse(open.contains { $0.hasPrefix("ci ") }, "CI wakes the lead only when asked for")
        // wake_on narrows the lines; the pr line always stays.
        let reviews = PullRequestLines.lines(s, pr: pr, filters: .init(wakeOn: ["review"], ignoreAuthors: ["BOB"], ignoreBots: false, ownLogin: nil))
        XCTAssertEqual(reviews, ["pr github.com/o/r#7", "review_decision CHANGES_REQUESTED",
                                 "review 20 carol COMMENTED https://github.com/o/r/pull/7#pullrequestreview-20",
                                 "review 25 me APPROVED https://github.com/o/r/pull/7#pullrequestreview-25"])
        // With the user's own pushes too, the push line follows them; a resolution by an ignored author shows no line.
        let pushes = PullRequestLines.lines(s, pr: pr, filters: .init(wakeOn: ["push", "resolve"], ignoreAuthors: ["bob"], ignoreBots: false, ownLogin: nil))
        XCTAssertEqual(pushes, ["pr github.com/o/r#7", "resolved 200 me", "push bbbbbbb me"])
        // A commit by an author without an account matches by name; nothing kept means no push line.
        var unlinked = s; unlinked.commits = [.init(oid: "ccccccc", name: "Build Bot[bot]", login: nil, ci: nil)]
        XCTAssertEqual(PullRequestLines.lines(unlinked, pr: pr, filters: .init(wakeOn: ["push", "ci"], ignoreAuthors: [], ignoreBots: true, ownLogin: nil)),
                       ["pr github.com/o/r#7", "ci none"])
        XCTAssertEqual(PullRequestLines.lines(unlinked, pr: pr, filters: .init(wakeOn: ["push"], ignoreAuthors: [], ignoreBots: false, ownLogin: nil)),
                       ["pr github.com/o/r#7", "push ccccccc Build Bot[bot]"])
    }

    func testAMissingPullRequestOrGraphQLErrorIsAPollFailure() {
        let fake = FakeGraphQL()
        fake.responses["main"] = try! JSONSerialization.data(withJSONObject: ["data": ["repository": ["pullRequest": NSNull()]]])
        XCTAssertThrowsError(try PullRequestQuery.fetch(pr, run: fake.run)) { XCTAssertTrue($0.localizedDescription.contains("no pull request"), $0.localizedDescription) }
        fake.responses["main"] = try! JSONSerialization.data(withJSONObject: ["errors": [["message": "Bad credentials"]]])
        XCTAssertThrowsError(try PullRequestQuery.fetch(pr, run: fake.run)) { XCTAssertTrue($0.localizedDescription.contains("Bad credentials"), $0.localizedDescription) }
    }

    func testWatchInputIsOnlyData() throws {
        let now = Date()
        let watch = try PullRequestWatch.parse(["url": "https://GitHub.com/Owner/Repo.name/pull/12/files#diff"], now: now)
        XCTAssertEqual(watch.url, "https://github.com/owner/repo.name/pull/12")
        XCTAssertEqual(watch.wakeOn, PullRequestWatch.defaultKinds); XCTAssertEqual(watch.everySeconds, 120); XCTAssertFalse(watch.ignoreBots)
        XCTAssertEqual(watch.key, "github.com/owner/repo.name#12")
        XCTAssertEqual(try PullRequestWatch.parse(["url": "https://ghe.example.com/a/b/pull/3", "wake_on": ["ci", "state"], "every_seconds": 600], now: now).wakeOn, ["state", "ci"])
        for bad: Object in [["url": "http://github.com/o/r/pull/1"], ["url": "https://github.com/o/r/issues/1"], ["url": "https://github.com:8443/o/r/pull/1"],
                            ["url": "https://github.com/o/r;x/pull/1"], ["url": "https://github.com/-o/r/pull/1"], ["url": "https://github.com/o/r/pull/1", "wake_on": []],
                            ["url": "https://github.com/o/r/pull/1", "wake_on": ["all"]], ["url": "https://github.com/o/r/pull/1", "every_seconds": 10],
                            ["url": "https://github.com/o/r/pull/1", "ignore_checks": "docs/*"], ["url": "https://github.com/o/r/pull/1", "ignore_checks": ["docs\0"]],
                            ["url": "https://github.com/o/r/pull/1", "ignore_checks": ["a\nb"]], ["url": "https://github.com/o/r/pull/1", "command": "gh pr view"], ["url": "https://github.com/o/r/pull/1", "ignore_authors": ["a\nb"]]] {
            XCTAssertThrowsError(try PullRequestWatch.parse(bad, now: now), "\(bad)")
        }
    }

    // MARK: Baseline and delivery

    func testBaselineQuietPeriodAndMaximumWait() {
        let t = Date()
        var w = LineWatch(armedAt: t)
        XCTAssertEqual(w.status, .waitingForFirstPoll)
        XCTAssertNil(w.observe(["pr x", "a"], at: t))
        XCTAssertEqual(w.baseline, ["pr x", "a"]); XCTAssertEqual(w.status, .unchanged)
        XCTAssertNil(w.observe(["pr x", "a"], at: t + 120)); XCTAssertEqual(w.status, .unchanged)
        // A change waits until it has stayed the same for the quiet period.
        XCTAssertNil(w.observe(["pr x", "a", "b"], at: t + 240)); XCTAssertEqual(w.status, .changed)
        XCTAssertNil(w.observe(["pr x", "a", "b"], at: t + 360))
        XCTAssertEqual(w.observe(["pr x", "a", "b"], at: t + 240 + LineWatch.quietPeriod), ["pr x", "a", "b"])
        // Back to the baseline before the quiet period: nothing to say.
        var back = LineWatch(armedAt: t)
        _ = back.observe(["a"], at: t); _ = back.observe(["b"], at: t + 120)
        XCTAssertNil(back.observe(["a"], at: t + 400)); XCTAssertEqual(back.status, .unchanged); XCTAssertNil(back.differsSince)
        // Lines that keep changing wake the lead after the maximum wait.
        var busy = LineWatch(armedAt: t)
        _ = busy.observe(["a"], at: t)
        var woke: [String]?, hit = 0
        for n in 1...20 where woke == nil { woke = busy.observe(["a", "\(n)"], at: t + Double(n) * 120); hit = n }
        XCTAssertEqual(woke, ["a", "\(hit)"])
        XCTAssertEqual(hit, 9, "The first poll at least maxWait after the change was first seen (t+120)")
        // "Poll now" skips the quiet period, and only if something changed.
        var forced = LineWatch(armedAt: t)
        _ = forced.observe(["a"], at: t)
        XCTAssertNil(forced.observe(["a"], at: t + 1, force: true))
        XCTAssertEqual(forced.observe(["a", "b"], at: t + 2, force: true), ["a", "b"])
    }

    func testTheBaselineMovesOnlyAfterDeliveryAndChangesDuringDeliveryWait() {
        let t = Date()
        var w = LineWatch(armedAt: t)
        _ = w.observe(["a"], at: t)
        _ = w.observe(["a", "b"], at: t + 100)
        let lines = w.observe(["a", "b"], at: t + 100 + LineWatch.quietPeriod)!
        w.woke(eventID: "e1", lines: lines, at: t + 300)
        // Not delivered yet, or delivery unknown: the same event stands and no other is asked for.
        XCTAssertFalse(w.settle { _ in false })
        XCTAssertEqual(w.baseline, ["a"])
        XCTAssertNil(w.observe(["a", "b", "c"], at: t + 400))
        XCTAssertNil(w.observe(["a", "b", "c"], at: t + 2000), "One event at a time, however long delivery takes")
        XCTAssertEqual(w.wake?.eventID, "e1")
        // Delivered: the baseline is what the event reported, so the later change is still pending.
        XCTAssertTrue(w.settle { $0 == "e1" })
        XCTAssertEqual(w.baseline, ["a", "b"]); XCTAssertEqual(w.baselineAt, t + 300)
        XCTAssertEqual(w.status, .changed); XCTAssertNil(w.wake)
        XCTAssertEqual(w.observe(["a", "b", "c"], at: t + 2100), ["a", "b", "c"], "It has been quiet since before delivery")
        // A delivered event whose lines are the latest leaves nothing pending.
        w.woke(eventID: "e2", lines: ["a", "b", "c"], at: t + 2100)
        XCTAssertTrue(w.settle { _ in true })
        XCTAssertEqual(w.status, .unchanged); XCTAssertNil(w.current)
    }

    func testRearmTakesANewBaselineAndIgnoresPollsStartedBefore() {
        let t = Date()
        var w = LineWatch(armedAt: t)
        _ = w.observe(["a"], at: t)
        _ = w.observe(["b"], at: t + 120)
        w.rearm(at: t + 200)
        XCTAssertEqual(w.status, .waitingForFirstPoll)
        XCTAssertNil(w.observe(["b"], at: t + 210, startedAt: t + 190), "That poll started before the rearm")
        XCTAssertNil(w.baseline)
        XCTAssertNil(w.observe(["b"], at: t + 330, startedAt: t + 320))
        XCTAssertEqual(w.baseline, ["b"])
    }

    func testThreeFailuresWakeOnceAndRecoveryRearmsTheWarning() {
        let t = Date()
        var w = LineWatch(armedAt: t)
        _ = w.observe(["a"], at: t)
        XCTAssertFalse(w.fail("gh: auth expired", at: t + 1))
        XCTAssertFalse(w.fail("gh: auth expired", at: t + 2))
        XCTAssertEqual(w.status, .error("gh: auth expired"))
        XCTAssertTrue(w.fail("gh: auth expired", at: t + 3))
        for n in 4...10 { XCTAssertFalse(w.fail("gh: auth expired", at: t + Double(n))) }
        XCTAssertNil(w.observe(["a"], at: t + 20))
        XCTAssertEqual(w.status, .unchanged); XCTAssertEqual(w.failures, 0)
        XCTAssertFalse(w.fail("x", at: t + 21)); XCTAssertFalse(w.fail("x", at: t + 22))
        XCTAssertTrue(w.fail("x", at: t + 23), "A new run of failures wakes the lead again")
        XCTAssertEqual(w.baseline, ["a"], "Failures leave the baseline alone")
    }

    func testDiffAndWakeText() {
        XCTAssertEqual(LineWatch.diff(from: ["pr p", "review_decision NONE", "comment 1 a issue u"], to: ["pr p", "review_decision CHANGES_REQUESTED", "comment 1 a issue u", "comment 2 b thread reply_to=1 v"]),
                       ["- review_decision NONE", "+ review_decision CHANGES_REQUESTED", "+ comment 2 b thread reply_to=1 v"])
        var check = GoalCheck(condition: "Reviewer replies", method: "Read the PR", nextCheck: Date())
        check.prWatch = try! PullRequestWatch.parse(["url": "https://github.com/o/r/pull/7"], now: Date())
        var watch = LineWatch(armedAt: Date()); _ = watch.observe(["pr github.com/o/r#7", "review_decision NONE"], at: Date(timeIntervalSince1970: 1_800_000_000))
        let text = Coordinator.pullRequestWakeText(check: check, watch: watch, lines: ["pr github.com/o/r#7", "review_decision APPROVED"], now: Date(timeIntervalSince1970: 1_800_003_600))
        XCTAssertTrue(text.hasPrefix("A watched PR changed: Reviewer replies\npr: https://github.com/o/r/pull/7\nbaseline: "), text)
        XCTAssertTrue(text.contains(" -> now "))
        XCTAssertTrue(text.contains("\n\n- review_decision NONE\n+ review_decision APPROVED\n\nThe baseline moves to these lines after delivery is confirmed."), text)
        // A very long diff is cut with a count.
        let many = (1...500).map { "comment \($0) x issue https://github.com/o/r/pull/7#issuecomment-\($0)" }
        let long = Coordinator.pullRequestWakeText(check: check, watch: watch, lines: ["pr github.com/o/r#7"] + many, now: Date())
        XCTAssertLessThanOrEqual(long.count, Coordinator.pullRequestWakeLimit)
        XCTAssertTrue(long.contains("more changed lines"))
    }
}
