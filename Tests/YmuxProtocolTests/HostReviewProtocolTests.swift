import XCTest
import YmuxProtocol

/// Guided review's wire types (feature `review`, docs/host-api.md "Review (v2)").
final class HostReviewProtocolTests: XCTestCase {
    func testReviewMethodsAreVersionTwoAndAFeature() {
        let methods: [HostAPI.Method] = [.reviewSource, .reviewMedia, .reviewComment, .reviewReply, .reviewSendKept, .reviewRequestUpdate, .reviewSet]
        XCTAssertEqual(methods.map(\.rawValue), ["review.source", "review.media", "review.comment", "review.reply", "review.sendKept", "review.requestUpdate", "review.set"])
        XCTAssertTrue(methods.allSatisfy { $0.version == 2 })
        XCTAssertTrue(HostAPI.features.contains("review"))
        let old = HostAPI.HelloResult(protocol: 2, hostName: "h", ymuxVersion: "0.186.0", hostID: "i", instanceID: "j", revision: 0, features: ["goal.setStatus", "attachments", "goal.attachment"])
        XCTAssertFalse(old.supports(.review), "a 0.186 host has no review")
    }

    func testReviewPullRequestRoundTripsAndRequiresItsOwnFeature() throws {
        XCTAssertEqual(HostAPI.Method.reviewPullRequest.rawValue, "review.pullRequest")
        XCTAssertEqual(HostAPI.Method.reviewPullRequest.version, 2)
        XCTAssertTrue(HostAPI.features.contains(HostAPI.Feature.reviewPullRequest.rawValue))
        var hello = HostAPI.HelloResult(protocol: 2, hostName: "h", ymuxVersion: "0.249.0", hostID: "i", instanceID: "j", revision: 0, features: ["review"])
        XCTAssertFalse(hello.supports(.reviewPullRequest))
        hello.features?.append("review.pullRequest")
        let encoder = HostJSON.encoder(), decoder = HostJSON.decoder()
        let decoded = try decoder.decode(HostAPI.HelloResult.self, from: encoder.encode(hello))
        XCTAssertTrue(decoded.supports(.reviewPullRequest))

        let query = HostAPI.ReviewPullRequestQuery(goalID: "goal", guideID: "guide")
        let request = try encoder.encode(query)
        XCTAssertEqual(try decoder.decode([String: String].self, from: request), ["goalID": "goal", "guideID": "guide"])
        XCTAssertEqual(try decoder.decode(HostAPI.ReviewPullRequestQuery.self, from: request), query)
        let link = HostAPI.ReviewPullRequest(url: "https://ghe.example.invalid/team/app/pull/42", number: 42)
        XCTAssertEqual(try decoder.decode(HostAPI.ReviewPullRequest.self, from: encoder.encode(link)), link)
        XCTAssertNil(try decoder.decode(HostAPI.ReviewPullRequest?.self, from: encoder.encode(Optional<HostAPI.ReviewPullRequest>.none)))
    }

    func testASourceRoundTripsAndOmitsFalseFlags() throws {
        let file = HostAPI.ReviewFile(path: "Sources/A.swift", status: "modified", oldBlob: String(repeating: "a", count: 40), newBlob: String(repeating: "b", count: 40),
                                      hunks: [HostAPI.ReviewHunk(oldStart: 4, oldCount: 1, newStart: 4, newCount: 2, removed: ["old \"quoted\""], added: ["new", "line\r"], newMissingNewline: true)])
        let untracked = HostAPI.ReviewFile(path: "notes.txt", status: "added", untracked: true, unloadedLines: 12, byteSize: 9000)
        let source = HostAPI.ReviewSource(guideID: "g", version: 2, isLatest: true, worktree: "/home/me/repo", head: "abc", branch: "feature", checkoutHead: "abc",
                                          files: [file], contents: ["Sources/A.swift": ["one", "new", "line\r"]], uncommitted: [untracked], notes: ["a note"],
                                          commits: ["def": HostAPI.ReviewCommitDiff(files: [file]), "bad": HostAPI.ReviewCommitDiff(error: "too large")])
        let data = try HostJSON.encoder().encode(source)
        let line = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(line.contains("\n"), "one line")
        XCTAssertFalse(line.contains("\"binary\""), "false flags aren't sent: \(line)")
        XCTAssertTrue(line.contains("\"newMissingNewline\":true"))
        XCTAssertEqual(try HostJSON.decoder().decode(HostAPI.ReviewSource.self, from: data), source)
        // A client ignores fields it doesn't know.
        let extended = line.replacingOccurrences(of: "\"isLatest\":true", with: "\"isLatest\":true,\"later\":{\"x\":1}")
        XCTAssertEqual(try HostJSON.decoder().decode(HostAPI.ReviewSource.self, from: Data(extended.utf8)), source)
    }

    func testCommandsKnowTheirMethodGoalAndRequestAndPersistInTheQueue() throws {
        let anchor = HostAPI.ReviewAnchor(file: "A.swift", side: "new", start: 3, end: 4, head: "abc", lines: ["x", "y"])
        let commands: [HostAPI.ReviewCommand] = [
            .comment(HostAPI.ReviewCommentPost(goalID: "goal", guideID: "g", version: 1, stepID: "s", anchor: anchor, context: 0, text: "Why?", keep: true, requestID: "r1")),
            .reply(HostAPI.ReviewReplyPost(goalID: "goal", guideID: "g", commentID: "c", text: "And?", requestID: "r2")),
            .sendKept(HostAPI.ReviewKeptSend(goalID: "goal", guideID: "g", commentID: "c", requestID: "r3")),
            .requestUpdate(HostAPI.ReviewUpdateRequest(goalID: "goal", guideID: "g", detail: "HEAD moved", requestID: "r4")),
            .set(HostAPI.ReviewChange(goalID: "goal", guideID: "g", change: "viewed", stepID: "s", fingerprint: "f", requestID: "r5")),
            .edit(HostAPI.ReviewCommentEdit(goalID: "goal", guideID: "g", commentID: "c", text: "Reworded", requestID: "r6")),
        ]
        XCTAssertEqual(commands.map(\.method), [.reviewComment, .reviewReply, .reviewSendKept, .reviewRequestUpdate, .reviewSet, .reviewEdit])
        XCTAssertEqual(commands.map(\.requestID), ["r1", "r2", "r3", "r4", "r5", "r6"])
        XCTAssertTrue(commands.allSatisfy { $0.goalID == "goal" })
        let queued = commands.map(HostClient.Command.review)
        XCTAssertEqual(queued.map(\.requestID), ["r1", "r2", "r3", "r4", "r5", "r6"])
        XCTAssertEqual(queued.map(\.goalID), Array(repeating: "goal", count: 6))
        // The client's snapshot keeps them across launches.
        let decoded = try HostJSON.decoder().decode([HostClient.Command].self, from: HostJSON.encoder().encode(queued))
        XCTAssertEqual(decoded, queued)
    }

    func testAGoalsGuidesAreOptionalJSON() throws {
        let goal = HostAPI.WorkspaceGoal(id: "g", managerID: "m", automaticOwner: false, ownerModel: nil, ownerSetupError: nil, parentGoalID: nil, requiresHumanCompletion: true,
                                         title: "T", detail: "", humanActions: [], projectIDs: [], newProjectRequested: false, workState: "agent", artifacts: [], checks: [],
                                         completionEvidence: "", coordinatorResult: nil, status: "active", completedAt: nil, snoozedUntil: nil, unseenUpdateAt: nil, unseenReplyAt: nil,
                                         starred: false, revision: 1, updatedAt: Date(timeIntervalSince1970: 0), reviewState: "none", reviewReason: "", discussionTotal: 0, recentEntries: [])
        let plain = String(decoding: try HostJSON.encoder().encode(goal), as: UTF8.self)
        XCTAssertFalse(plain.contains("reviewGuides"), "a goal without guides sends none")
        XCTAssertFalse(plain.contains("reviewGuideOrder"))
        var reviewed = goal
        reviewed.reviewGuides = [.object(["id": .string("guide"), "versions": .array([]), "createdAt": .number(800_000_000.25)])]
        reviewed.reviewGuideOrder = ["guide"]
        reviewed.shownReviewGuideID = "guide"
        XCTAssertEqual(try HostJSON.decoder().decode(HostAPI.WorkspaceGoal.self, from: HostJSON.encoder().encode(reviewed)), reviewed)
        // An older client's goal (no such fields) still decodes.
        let legacy = try HostJSON.decoder().decode(HostAPI.WorkspaceGoal.self, from: Data(plain.utf8))
        XCTAssertNil(legacy.reviewGuides)
        XCTAssertNil(legacy.reviewGuideOrder)
    }
}
