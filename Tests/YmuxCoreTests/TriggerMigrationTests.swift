import XCTest
@testable import YmuxCore

/// Trigger migration: checks an older ymux saved with `prWatch` / `issueWatch` read as waits on
/// the built-in triggers with the same `LineWatch`, and are written back with the old keys
/// too, so the first poll after the upgrade behaves as before and an older build still reads them.
/// The rows are the ones ymux Dev 2daa031 saved for a real merged PR (with a wake-up waiting for
/// delivery), a real repository's issues (unchanged) and a pull request that doesn't exist
/// (failing, its failure already reported), plus a plain timed check.
final class TriggerMigrationTests: XCTestCase {
    static let oldChecks = #"""
[
 {
  "condition": "Upstream PR #23446 gets new reviews, comments or pushes",
  "id": "B3D96482-A197-4724-B18F-11D879D6A490",
  "method": "Read the PR on GitHub",
  "nextCheck": 818142412,
  "prWatch": {
   "everySeconds": 120,
   "ignoreAuthors": [],
   "ignoreBots": false,
   "url": "https://github.com/atom/atom/pull/23446",
   "wakeOn": [
    "state",
    "review",
    "comment",
    "resolve",
    "push"
   ],
   "watch": {
    "armedAt": 817883212.254068,
    "baseline": [
     "pr github.com/atom/atom#23446",
     "state MERGED",
     "draft false",
     "review_decision NONE",
     "review 847781492 sadick254 APPROVED https://github.com/atom/atom/pull/23446#pullrequestreview-847781492",
     "comment 1003859746 icecream17 issue https://github.com/atom/atom/pull/23446#issuecomment-1003859746",
     "comment 1004405758 M3TIOR issue https://github.com/atom/atom/pull/23446#issuecomment-1004405758",
     "push 8b2e42e M3TIOR"
    ],
    "baselineAt": 817883231.504596,
    "current": [
     "pr github.com/atom/atom#23446",
     "state MERGED",
     "draft false",
     "review_decision NONE",
     "review 847781492 sadick254 APPROVED https://github.com/atom/atom/pull/23446#pullrequestreview-847781492",
     "comment 1003859746 icecream17 issue https://github.com/atom/atom/pull/23446#issuecomment-1003859746",
     "comment 1004405758 M3TIOR issue https://github.com/atom/atom/pull/23446#issuecomment-1004405758",
     "comment 1008877972 ian-bertolacci issue https://github.com/atom/atom/pull/23446#issuecomment-1008877972",
     "push 8b2e42e M3TIOR"
    ],
    "currentSince": 817883256.794604,
    "differsSince": 817883256.794604,
    "failureWoken": false,
    "failures": 0,
    "lastPollAt": 817883256.794604,
    "wake": {
     "eventID": "018281AF-7EBD-4BF7-AB5D-D8137EAC2526",
     "lines": [
      "pr github.com/atom/atom#23446",
      "state MERGED",
      "draft false",
      "review_decision NONE",
      "review 847781492 sadick254 APPROVED https://github.com/atom/atom/pull/23446#pullrequestreview-847781492",
      "comment 1003859746 icecream17 issue https://github.com/atom/atom/pull/23446#issuecomment-1003859746",
      "comment 1004405758 M3TIOR issue https://github.com/atom/atom/pull/23446#issuecomment-1004405758",
      "comment 1008877972 ian-bertolacci issue https://github.com/atom/atom/pull/23446#issuecomment-1008877972",
      "push 8b2e42e M3TIOR"
     ],
     "observedAt": 817883256.794604
    }
   }
  }
 },
 {
  "condition": "New fuzzy-finder issues or comments by lee-dohm or ozra",
  "id": "7CFEF7D8-664E-4F4D-9D7D-7D7BCD641D5E",
  "issueWatch": {
   "authors": [
    "lee-dohm",
    "ozra"
   ],
   "comments": true,
   "everySeconds": 300,
   "labels": [],
   "repo": "https://github.com/atom/fuzzy-finder",
   "watch": {
    "armedAt": 817883212.254068,
    "baseline": [
     "repo github.com/atom/fuzzy-finder",
     "issue #56 open by lee-dohm",
     "issue #256 open by lee-dohm",
     "issue #344 open by ozra",
     "issue #355 open by ozra"
    ],
    "baselineAt": 817883234.155709,
    "currentSince": 817883234.155709,
    "failureWoken": false,
    "failures": 0,
    "lastPollAt": 817883234.155709
   }
  },
  "method": "gh issue list -R atom/fuzzy-finder",
  "nextCheck": 818142412
 },
 {
  "condition": "Upstream PR #21000 lands",
  "id": "A16A27B8-EB8E-46A1-8806-B08206319819",
  "method": "Read the PR on GitHub",
  "nextCheck": 818142412,
  "prWatch": {
   "everySeconds": 120,
   "ignoreAuthors": [],
   "ignoreBots": false,
   "url": "https://github.com/atom/atom/pull/21000",
   "wakeOn": [
    "state",
    "review",
    "comment",
    "resolve",
    "push"
   ],
   "watch": {
    "armedAt": 817883212.254068,
    "failureWoken": true,
    "failures": 3,
    "lastError": "GitHub: Could not resolve to a PullRequest with the number of 21000.",
    "lastPollAt": 817883235.366367
   }
  }
 },
 {
  "condition": "Release notes for 1.61 are published",
  "id": "D30BB612-F0E8-48B6-BBE3-D864B6E7E852",
  "method": "Read the releases page",
  "nextCheck": 818142412
 }
]
"""#

    /// The check as the 2daa031 build declared it: synthesized Codable with these keys.
    struct LegacyGoalCheck: Codable, Equatable {
        var id: String
        var condition: String
        var method: String
        var nextCheck: Date
        var requestedAt: Date?
        var askCount: Int?
        var prWatch: PullRequestWatch?
        var issueWatch: IssueWatch?
    }

    var oldObjects: [[String: Any]] { try! JSONSerialization.jsonObject(with: Data(Self.oldChecks.utf8)) as! [[String: Any]] }
    func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T { try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object)) }

    func testOldRowsReadAsBuiltinTriggerWaitsWithTheSameWatch() throws {
        let checks = try JSONDecoder().decode([GoalCheck].self, from: Data(Self.oldChecks.utf8))
        XCTAssertEqual(checks.count, 4)
        for (check, object) in zip(checks, oldObjects) {
            let legacy = try decode(LegacyGoalCheck.self, object)
            XCTAssertEqual(check.id, legacy.id); XCTAssertEqual(check.condition, legacy.condition); XCTAssertEqual(check.nextCheck, legacy.nextCheck)
            XCTAssertEqual(check.prWatch, legacy.prWatch, check.condition)
            XCTAssertEqual(check.issueWatch, legacy.issueWatch, check.condition)
        }
        let pr = try XCTUnwrap(checks[0].trigger)
        XCTAssertEqual(pr.name, "github.pr"); XCTAssertEqual(pr.version, "builtin"); XCTAssertEqual(pr.everySeconds, 120)
        XCTAssertEqual(pr.args["url"], .string("https://github.com/atom/atom/pull/23446"))
        XCTAssertEqual(pr.watch.wake?.eventID, "018281AF-7EBD-4BF7-AB5D-D8137EAC2526")
        XCTAssertEqual(pr.watch.baseline?.count, 8); XCTAssertEqual(pr.watch.current?.count, 9)
        let issues = try XCTUnwrap(checks[1].trigger)
        XCTAssertEqual(issues.name, "github.issues"); XCTAssertEqual(issues.args["authors"], .strings(["lee-dohm", "ozra"]))
        XCTAssertEqual(issues.watch.baseline?.count, 5); XCTAssertNil(issues.watch.wake)
        let failing = try XCTUnwrap(checks[2].trigger)
        XCTAssertEqual(failing.watch.failures, 3); XCTAssertTrue(failing.watch.failureWoken); XCTAssertNil(failing.watch.baseline)
        XCTAssertNil(checks[3].trigger); XCTAssertNil(checks[3].polledWatch)
        XCTAssertEqual(checks.map { $0.polledWatch?.key }, ["github.com/atom/atom#23446", "github.com/atom/fuzzy-finder issues", "github.com/atom/atom#21000", nil])
    }

    /// Written back, the old keys carry the same values, so a downgraded ymux reads every
    /// baseline, waiting wake-up and failure count as it left them.
    func testWrittenRowsStillCarryTheOldKeysForADowngrade() throws {
        let checks = try JSONDecoder().decode([GoalCheck].self, from: Data(Self.oldChecks.utf8))
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(checks)) as! [[String: Any]]
        for (row, old) in zip(written, oldObjects) {
            for key in ["prWatch", "issueWatch"] {
                XCTAssertEqual((row[key] as? NSDictionary), (old[key] as? NSDictionary), key)
            }
            XCTAssertEqual(try decode(LegacyGoalCheck.self, row), try decode(LegacyGoalCheck.self, old))
        }
        XCTAssertNotNil(written[0]["trigger"]); XCTAssertNil(written[3]["trigger"])
        // And this build reads its own rows back unchanged.
        XCTAssertEqual(try JSONDecoder().decode([GoalCheck].self, from: JSONEncoder().encode(checks)), checks)
    }

    /// A row a newer build wrote for a script trigger has no old keys; an older build reads it
    /// as a plain timed check, and this build keeps the wait.
    func testScriptTriggerRowsReadAsTimedChecksOnAnOlderBuild() throws {
        var check = GoalCheck(condition: "npm publishes 2.0", method: "npm view", nextCheck: Date(timeIntervalSinceReferenceDate: 818142412))
        check.trigger = TriggerWait(name: "npm.release", args: ["package": .string("left-pad")], everySeconds: 600, version: String(repeating: "a", count: 64), watch: LineWatch(armedAt: Date(timeIntervalSinceReferenceDate: 817883212)))
        let row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(check)) as! [String: Any]
        XCTAssertNil(row["prWatch"]); XCTAssertNil(row["issueWatch"])
        let legacy = try decode(LegacyGoalCheck.self, row)
        XCTAssertNil(legacy.prWatch); XCTAssertNil(legacy.issueWatch); XCTAssertEqual(legacy.id, check.id)
        XCTAssertEqual(try decode(GoalCheck.self, row), check)
        // Setting a nil prWatch doesn't drop a script trigger's wait.
        check.prWatch = nil
        XCTAssertEqual(check.trigger?.name, "npm.release")
    }

    // MARK: The first poll after the upgrade

    @MainActor private func fixture() throws -> (Coordinator, URL, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-trigger-migration-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/work")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        var owner = Session(projectID: project.path, title: "Owner", workspace: project.path, manager: true)
        owner.threadID = "owner-thread"
        var goal = Goal(managerID: owner.id, title: "Port fuzzy-finder fixes from upstream Atom")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"
        goal.coordinatorGeneration = 1; owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        goal.checks = try JSONDecoder().decode([GoalCheck].self, from: Data(Self.oldChecks.utf8))
        goal.reviewEvents = [
            GoalReviewEvent(id: "99325720-A1B4-4BF0-AE19-E424EB913852", reason: "A watched PR can't be polled: “Upstream PR #21000 lands”", generation: 1, observedRevision: 3, createdAt: Date(timeIntervalSinceReferenceDate: 817883235)),
            GoalReviewEvent(id: "018281AF-7EBD-4BF7-AB5D-D8137EAC2526", reason: "A watched PR changed: Upstream PR #23446 gets new reviews, comments or pushes", generation: 2, observedRevision: 3, createdAt: Date(timeIntervalSinceReferenceDate: 817883256))]
        goal.reviewGeneration = 2
        c.state.sessions = [owner]; c.state.goals = [goal]
        c.ghExecutable = "/nonexistent/gh"
        return (c, root, goal.id)
    }

    /// #23446 as GitHub returns it: the 9 lines the waiting wake-up carries.
    var merged: PullRequestSnapshot {
        var s = PullRequestSnapshot(); s.state = "MERGED"
        s.reviews = [.init(id: 847781492, author: .init(login: "sadick254", bot: false), state: "APPROVED", url: "https://github.com/atom/atom/pull/23446#pullrequestreview-847781492")]
        s.comments = [(1003859746, "icecream17"), (1004405758, "M3TIOR"), (1008877972, "ian-bertolacci")].map {
            .init(id: $0.0, author: .init(login: $0.1, bot: false), url: "https://github.com/atom/atom/pull/23446#issuecomment-\($0.0)", replyTo: nil, pending: false)
        }
        s.commits = [.init(oid: "8b2e42e0aa", name: "M3TIOR", login: "M3TIOR", ci: nil)]
        return s
    }
    func issues(_ extra: [IssueSnapshot.Issue] = []) -> IssueSnapshot {
        IssueSnapshot(issues: [(56, "lee-dohm"), (256, "lee-dohm"), (344, "ozra"), (355, "ozra")].map { .init(number: $0.0, author: $0.1, labels: [], comments: []) } + extra)
    }

    /// No false wake-up and no lost one: the same lines queue nothing, the waiting wake-up's
    /// delivery still moves the baseline, the unchanged issues stay unchanged, a new issue
    /// wakes at once, and the failing pull request keeps failing without a second note.
    @MainActor func testTheFirstPollsAfterTheUpgradeBehaveAsBefore() throws {
        let (c, root, id) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let pr = PullRequest(URL(string: "https://github.com/atom/atom/pull/23446")!)!
        let missing = PullRequest(URL(string: "https://github.com/atom/atom/pull/21000")!)!
        let repo = GitRepository(host: "github.com", owner: "atom", name: "fuzzy-finder")
        let before = c.state.goals![0]

        c.applyPullRequestPoll("github.com/atom/atom#23446", pr: pr, result: .success(merged), login: "me", startedAt: now, now: now)
        c.applyIssuePoll("github.com/atom/fuzzy-finder issues", repo: repo, result: .success(issues()), login: "me", startedAt: now, now: now)
        c.applyPullRequestPoll("github.com/atom/atom#21000", pr: missing, result: .failure(YmuxError.message("GitHub: Could not resolve to a PullRequest with the number of 21000.")), login: nil, startedAt: now, now: now)

        var goal = c.state.goals![0]
        XCTAssertEqual(goal.reviewEvents?.map(\.id), before.reviewEvents?.map(\.id), "No new wake-up or failure note")
        XCTAssertEqual(goal.checks[0].prWatch?.watch.wake, before.checks[0].prWatch?.watch.wake, "The waiting wake-up is kept")
        XCTAssertEqual(goal.checks[0].prWatch?.watch.baseline, before.checks[0].prWatch?.watch.baseline)
        XCTAssertEqual(goal.checks[1].issueWatch?.watch.baseline, before.checks[1].issueWatch?.watch.baseline)
        XCTAssertNil(goal.checks[1].issueWatch?.watch.current)
        XCTAssertEqual(goal.checks[2].prWatch?.watch.failures, 4); XCTAssertEqual(goal.checks[2].prWatch?.watch.failureWoken, true)

        // The waiting wake-up reaches the lead: the baseline moves to its 9 lines.
        c.state.goals?[0].reviewEvents?[1].delivery = "delivered"
        c.settlePullRequestWatches()
        goal = c.state.goals![0]
        XCTAssertNil(goal.checks[0].prWatch?.watch.wake)
        XCTAssertEqual(goal.checks[0].prWatch?.watch.baseline, before.checks[0].prWatch?.watch.wake?.lines)
        XCTAssertEqual(goal.checks[0].trigger?.watch.baseline?.count, 9)

        // A new issue wakes at once with only that line.
        c.applyIssuePoll("github.com/atom/fuzzy-finder issues", repo: repo, result: .success(issues([.init(number: 400, author: "ozra", labels: [], comments: [])])), login: "me", startedAt: now, now: now.addingTimeInterval(300))
        goal = c.state.goals![0]
        let wake = try XCTUnwrap(goal.reviewEvents?.last)
        XCTAssertTrue(wake.reason.hasPrefix("A watched repository's issues changed: New fuzzy-finder issues"), wake.reason)
        XCTAssertTrue(wake.reason.contains("+ issue #400 open by ozra"), wake.reason)
        XCTAssertFalse(wake.reason.contains("#355"), wake.reason)
        XCTAssertEqual(goal.checks[1].issueWatch?.watch.wake?.eventID, wake.id)
        _ = id
    }
}
