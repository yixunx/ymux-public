import UIKit
import XCTest
import YmuxProtocol
@testable import ymux

/// #261: the home list's own order, images becoming what a reply carries, and queued
/// status changes and images surviving the app's cache.
final class PhoneOrderingTests: XCTestCase {
    private func goal(_ id: String, activity: Double?, updated: Double = 0, order: Int = 0, parent: String? = nil, starred: Bool = false, unseen: Bool = false,
                      status: String = "active", snoozed: Bool = false, finished: Double? = nil, actions: [String] = []) -> HostAPI.GoalSummary {
        HostAPI.GoalSummary(id: id, title: id.capitalized, parentID: parent, status: status, viewStatus: snoozed ? "snoozed" : status, phase: "idle", phaseTitle: "Idle",
                            needsYouCount: 0, humanActions: actions, unseen: unseen, unseenUpdates: unseen, unseenReviewReplies: false, running: false,
                            starred: starred, attentionNote: nil, projectIDs: [], projectName: nil, lead: nil, order: order,
                            updatedAt: Date(timeIntervalSince1970: updated), finishedAt: finished.map(Date.init(timeIntervalSince1970:)),
                            lastActivityAt: activity.map(Date.init(timeIntervalSince1970:)))
    }

    func testUnreadFirstThenNewestActivityNotTheSidebarsOrder() {
        let goals = [goal("old", activity: 10, order: 0), goal("new", activity: 30, order: 1), goal("unreadold", activity: 5, order: 2, unseen: true),
                     goal("unreadnew", activity: 20, order: 3, unseen: true), goal("middle", activity: 25, order: 4)]
        let sections = GoalGroups.sections(goals)
        XCTAssertEqual(sections.map(\.title), ["Recent"])
        XCTAssertEqual(sections[0].rows.map(\.id), ["unreadnew", "unreadold", "new", "middle", "old"])
    }
    func testStarredStayInViewInTheirOwnSectionWithTheSameRule() {
        let goals = [goal("a", activity: 50), goal("s1", activity: 1, starred: true), goal("s2", activity: 2, starred: true, unseen: true), goal("s3", activity: 3, starred: true)]
        let sections = GoalGroups.sections(goals)
        XCTAssertEqual(sections.map(\.title), ["Starred", "Recent"])
        XCTAssertEqual(sections[0].rows.map(\.id), ["s2", "s3", "s1"])
    }
    /// #373: a Mac with groups lists them in its order, each with its goals by the same rule,
    /// leaving out empty ones; the rest are Recent. A name may be any title, so a section is
    /// known by its group's ID. `starred` (for older phones) doesn't make a Starred section then.
    func testTheMacsGroupsReplaceStarred() {
        func grouped(_ g: HostAPI.GoalSummary, _ group: String?) -> HostAPI.GoalSummary { var g = g; g.groupID = group; return g }
        let goals = [grouped(goal("a", activity: 50), nil), grouped(goal("h1", activity: 1, starred: true), "home"), grouped(goal("h2", activity: 2, starred: true, unseen: true), "home"),
                     grouped(goal("w1", activity: 3, starred: true), "work"), grouped(goal("sub", activity: 9, parent: "w1", starred: true), "work"),
                     grouped(goal("gone", activity: 4, starred: true), "deleted"), grouped(goal("z", activity: 5, starred: true, snoozed: true), nil)]
        let groups = [HostAPI.GoalGroupInfo(id: "work", name: "Work"), HostAPI.GoalGroupInfo(id: "empty", name: "Empty"),
                      HostAPI.GoalGroupInfo(id: "home", name: "Recent"), HostAPI.GoalGroupInfo(id: "x", name: "Done")]
        let sections = GoalGroups.sections(goals, groups: groups)
        XCTAssertEqual(sections.map(\.title), ["Work", "Recent", "Recent", "Snoozed"], "the Mac's order; an empty group isn't listed")
        XCTAssertEqual(sections.map(\.id), ["group:work", "group:home", "Recent", "Snoozed"])
        XCTAssertEqual(sections[0].rows.map(\.id), ["sub", "w1"], "a subgoal in its parent's group, as its own row")
        XCTAssertEqual(sections[1].rows.map(\.id), ["h2", "h1"], "unread first, then the newest")
        XCTAssertEqual(sections[2].rows.map(\.id), ["a", "gone"], "a goal whose group the phone doesn't know yet is in Recent")
        // From an older Mac (no groups): Starred, from `starred`.
        XCTAssertEqual(GoalGroups.sections(goals).map(\.title), ["Starred", "Recent", "Snoozed"])
    }
    func testASubgoalIsItsOwnRowWithItsParentsTitle() {
        let goals = [goal("parent", activity: 1), goal("child", activity: 9, parent: "parent"), goal("other", activity: 5)]
        let rows = GoalGroups.sections(goals)[0].rows
        XCTAssertEqual(rows.map(\.id), ["child", "other", "parent"], "a busy subgoal isn't hidden under a quiet parent")
        XCTAssertEqual(rows[0].parentTitle, "Parent"); XCTAssertNil(rows[1].parentTitle)
    }
    func testSnoozedAndDoneComeLastAndStartClosed() {
        let goals = [goal("z1", activity: 1, starred: true, snoozed: true), goal("z2", activity: 2, snoozed: true), goal("a", activity: 0),
                     goal("d1", activity: 99, status: "done", finished: 10), goal("d2", activity: 1, status: "done", finished: 20)]
        let sections = GoalGroups.sections(goals)
        XCTAssertEqual(sections.map(\.title), ["Recent", "Snoozed", "Done"], "a snoozed starred goal waits in Snoozed")
        XCTAssertEqual(sections[1].rows.map(\.id), ["z2", "z1"]); XCTAssertEqual(sections[2].rows.map(\.id), ["d2", "d1"], "newest finished first")
        XCTAssertEqual(GoalGroups.collapsedByDefault, ["Background", "Closed runs", "Snoozed", "Done"])
    }
    /// #279: what the Mac lists in Background has its own section after Recent, closed at first;
    /// a background goal the Mac lists elsewhere (it needs you, or works on an older Mac) stays in Recent.
    func testBackgroundGoalsHaveTheirOwnSection() {
        var waiting = goal("quiet", activity: 5); waiting.background = true; waiting.inBackground = true
        var working = goal("busy", activity: 1); working.background = true; working.inBackground = false
        var older = goal("older", activity: 9); older.inBackground = true
        let sections = GoalGroups.sections([goal("a", activity: 3), waiting, working, older, goal("z", activity: 2, snoozed: true)])
        XCTAssertEqual(sections.map(\.title), ["Recent", "Background", "Snoozed"])
        XCTAssertEqual(sections[0].rows.map(\.id), ["a", "busy"]); XCTAssertEqual(sections[1].rows.map(\.id), ["older", "quiet"])
    }
    /// #295: the Mac keeps a busy background goal in Background (`inBackground`), and the header
    /// counts its top-level goals at work (`busy`); runs closed quietly by their lead are under
    /// Closed runs, not Done. An older Mac sends no `busy` and no `closedInBackground`: nothing counted, all in Done.
    func testBackgroundCountsGoalsAtWorkAndClosedRunsStayOutOfDone() {
        func bg(_ id: String, busy: Bool, parent: String? = nil) -> HostAPI.GoalSummary {
            var g = goal(id, activity: 1, parent: parent); g.background = true; g.inBackground = true; g.busy = busy; return g
        }
        var problem = goal("problem", activity: 8); problem.background = true; problem.inBackground = false; problem.backgroundProblem = "The lead agent's last turn failed."
        var quiet = goal("quiet", activity: 1, status: "done", finished: 20); quiet.background = true; quiet.closedInBackground = true
        let mine = goal("mine", activity: 1, status: "done", finished: 10)
        let goals = [bg("scan", busy: true), bg("child", busy: true, parent: "scan"), bg("watch", busy: false), bg("audit", busy: true), problem, quiet, mine]
        let sections = GoalGroups.sections(goals)
        XCTAssertEqual(sections.map(\.title), ["Recent", "Background", "Closed runs", "Done"])
        XCTAssertEqual(sections[0].rows.map(\.id), ["problem"], "a goal with a problem is with the others")
        XCTAssertEqual(sections[1].running, 2, "scan and audit; scan's subgoal counts with it")
        XCTAssertEqual(sections[2].rows.map(\.id), ["quiet"]); XCTAssertEqual(sections[3].rows.map(\.id), ["mine"])
        XCTAssertTrue(GoalGroups.collapsedByDefault.contains("Closed runs"))
        XCTAssertTrue(GoalStatus.agentWorking(bg("pending", busy: true)), "busy without a turn still shows the ring")
        var old = bg("old", busy: false); old.busy = nil
        var oldDone = goal("oldDone", activity: 1, status: "done"); oldDone.background = true
        XCTAssertEqual(GoalGroups.sections([old, oldDone]).map { "\($0.title):\($0.running)" }, ["Background:0", "Done:0"])
    }
    func testAnOlderMacsGoalsSortByTheirLastChange() {
        let goals = [goal("a", activity: nil, updated: 5, order: 0), goal("b", activity: nil, updated: 9, order: 1), goal("c", activity: nil, updated: 9, order: 0)]
        XCTAssertEqual(GoalGroups.sections(goals)[0].rows.map(\.id), ["c", "b", "a"], "ties keep the Mac's order, so rows don't shuffle")
    }
    func testNeedsYouListsTheNewestFirst() {
        let goals = [goal("old", activity: 1, actions: ["Old question"]), goal("new", activity: 2, actions: ["New question"])]
        XCTAssertEqual(GoalGroups.requests(goals).map(\.text), ["New question", "Old question"])
    }
}

final class DiscussionImagesTests: XCTestCase {
    func testImagesAreSplitOutAndEverythingElseStaysMarkdown() {
        let markdown = "Here's the shelf.\n\n![Image](assets/G/A.png)\n\nAnd [the list](assets/G/B/list.txt), ![web](https://example.com/x.png) and\n\n![Image](assets/G/C.png)"
        XCTAssertEqual(DiscussionParts.split(markdown), [
            .text("Here's the shelf."), .image(path: "assets/G/A.png"),
            .text("And [the list](assets/G/B/list.txt), ![web](https://example.com/x.png) and"), .image(path: "assets/G/C.png")])
        XCTAssertEqual(DiscussionParts.split("Plain"), [.text("Plain")])
        XCTAssertEqual(DiscussionParts.split("![x](assets/G/../secret.png)"), [.text("![x](assets/G/../secret.png)")], "a path the host refuses stays as text")
    }

    @MainActor func testAnImageIsDownloadedOnceAndThenComesFromDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-images-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let images = AttachmentImages(directory: directory)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let png = UIGraphicsImageRenderer(size: CGSize(width: 2000, height: 1000), format: format).pngData { context in
            UIColor.systemOrange.setFill(); context.fill(CGRect(x: 0, y: 0, width: 2000, height: 1000))
        }
        let counter = Counter()
        let fetch: @Sendable () async throws -> Data = { await counter.add(); try await Task.sleep(nanoseconds: 50_000_000); return png }
        async let first = images.thumbnail(goalID: "g", path: "assets/g/a.png", fetch: fetch)
        async let second = images.thumbnail(goalID: "g", path: "assets/g/a.png", fetch: fetch)
        let (a, b) = await (first, second)
        let fetched = await counter.count
        XCTAssertEqual(fetched, 1, "two views asking at once share one download")
        let thumb = try XCTUnwrap(a); XCTAssertNotNil(b)
        XCTAssertEqual(thumb.size.width * thumb.scale, AttachmentImages.thumbnailPixels, "decoded small")
        // A new cache over the same folder (the app relaunched) reads the file, not the Mac.
        let again = AttachmentImages(directory: directory)
        let full = await again.full(goalID: "g", path: "assets/g/a.png") { XCTFail("downloaded again"); return Data() }
        XCTAssertEqual(full.map { $0.size.width * $0.scale }, 2000)
        let refused = await again.thumbnail(goalID: "g", path: "assets/g/missing.png") { throw HostAPI.Failure(.notFound, "no") }
        XCTAssertNil(refused)
        again.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: again.file(goalID: "g", path: "assets/g/a.png").path))
    }
    func testTheDiskCacheIsTrimmedOldestFirst() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-trim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (n, name) in ["old", "middle", "new"].enumerated() {
            let url = directory.appendingPathComponent(name)
            try Data(repeating: 1, count: 1000).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(n * 100))], ofItemAtPath: url.path)
        }
        AttachmentImages.trim(directory, to: 2500)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), ["middle", "new"])
    }
}

private actor Counter { var count = 0; func add() { count += 1 } }

final class PhoneImagesTests: XCTestCase {
    private func image(width: Int, height: Int, orientation: UIImage.Orientation = .up, noisy: Bool = false) -> UIImage {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let cg = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            if noisy {
                // Random pixels don't compress, like a detailed photo.
                var generator = SystemRandomNumberGenerator()
                for y in stride(from: 0, to: height, by: 2) { for x in stride(from: 0, to: width, by: 2) {
                    UIColor(red: .random(in: 0...1, using: &generator), green: .random(in: 0...1, using: &generator), blue: .random(in: 0...1, using: &generator), alpha: 1).setFill()
                    context.fill(CGRect(x: x, y: y, width: 2, height: 2))
                } }
            }
        }.cgImage!
        return UIImage(cgImage: cg, scale: 1, orientation: orientation)
    }
    private func pixels(_ png: Data) -> CGSize { let i = UIImage(data: png)!; return CGSize(width: i.size.width * i.scale, height: i.size.height * i.scale) }

    func testAScreenshotKeepsItsPixelsAsPNG() throws {
        let jpeg = image(width: 1206, height: 2622).jpegData(compressionQuality: 0.9)!
        let pending = try PhoneImages.pending(jpeg, used: 0)
        XCTAssertEqual(Array(pending.png.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "PNG, as the Mac stores a pasted image")
        XCTAssertEqual(pixels(pending.png), CGSize(width: 1206, height: 2622))
    }
    func testAPhotoTakenSidewaysIsStoredUpright() throws {
        let sideways = image(width: 300, height: 200, orientation: .right)
        XCTAssertEqual(pixels(try PhoneImages.png(sideways, budget: 6_000_000)), CGSize(width: 200, height: 300))
    }
    func testABigPhotoIsScaledDownToFitWhatsLeft() throws {
        let photo = image(width: 800, height: 600, noisy: true)
        let budget = 300_000
        XCTAssertGreaterThan(photo.pngData()!.count, budget, "too big as it is")
        let png = try PhoneImages.png(photo, budget: budget)
        XCTAssertLessThanOrEqual(png.count, budget)
        let size = pixels(png)
        XCTAssertLessThan(size.width, 800); XCTAssertEqual(size.width / size.height, 4.0 / 3.0, accuracy: 0.01, "keeps its shape")
    }
    func testAReplyStopsTakingImagesWhenItsFull() throws {
        var images: [PendingImage] = []
        let png = image(width: 40, height: 40).pngData()!
        XCTAssertThrowsError(try PhoneImages.pending(png, used: HostAPI.Attachment.maximumTotalBytes - 1000)) { XCTAssertEqual($0 as? PhoneImages.Failure, .full) }
        for _ in 0..<PhoneImages.maximumCount { try PhoneImages.add(png, to: &images) }
        XCTAssertThrowsError(try PhoneImages.add(png, to: &images)) { XCTAssertEqual($0 as? PhoneImages.Failure, .full) }
        XCTAssertThrowsError(try PhoneImages.add(Data("not an image".utf8), to: &images))
    }
}

final class QueuedActionsStorageTests: XCTestCase {
    func testQueuedStatusChangesAndImagesSurviveARestart() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = CacheStore(url: url)
        let done = HostClient.Command.setStatus(HostAPI.GoalStatusChange(goalID: "g", status: "done", requestID: UUID().uuidString))
        let reply = HostClient.Command.reply(HostAPI.Reply(goalID: "g", text: "See this", requestID: UUID().uuidString, attachments: [.init(data: Data([0x89, 0x50, 1, 2]))]))
        let hello = HostAPI.HelloResult(protocol: 1, hostName: "Studio", ymuxVersion: "1", hostID: "h", instanceID: "i", revision: 0, features: ["goal.setStatus", "attachments"])
        let snapshot = HostClient.Snapshot(hello: hello, goals: [:], details: [:], discussions: [:], watched: [], queue: [done, reply], outcomes: [:], updatedAt: nil, projects: [], models: [])
        store.save(AppCache(client: snapshot, sent: [done.requestID: done, reply.requestID: reply], hostName: "Studio"), wait: true)
        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.client.queue, [done, reply])
        XCTAssertEqual(loaded.client.hello?.supports(.attachments), true, "the app offers images offline when the Mac last said it takes them")
        XCTAssertEqual(reply.imageCount, 1); XCTAssertEqual(done.summary, "Mark the goal as done")
    }
}
