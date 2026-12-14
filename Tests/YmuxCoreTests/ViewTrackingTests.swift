import XCTest
import Observation
@testable import YmuxCore

/// A body redraws when what it read of the view changes, and only then (`ViewTracking`).
final class ViewTrackingTests: XCTestCase {
    @MainActor private func coordinator() throws -> (Coordinator, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-tracking-" + UUID().uuidString)
        return (try Coordinator(directory: root.appendingPathComponent("data")), root)
    }

    /// Reads `read` as a body would, and reports whether the next publish redraws it.
    private final class Body: @unchecked Sendable {
        var redrawn = false
        init(_ read: @escaping () -> Void) { withObservationTracking(read) { [weak self] in self?.redrawn = true } }
    }

    private func session(_ title: String) -> Session {
        var s = Session(projectID: "p", title: title, workspace: "/tmp")
        s.threadID = UUID().uuidString; s.activity = "Idle"
        return s
    }

    @MainActor func testABodyRedrawsForTheFieldsItReadAndNoOthers() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.goals = [Goal(managerID: "m", title: "One")]
        c.state.sessions = [session("A")]
        c.tracking.publish()
        let goals = Body { _ = c.view.state.goals }
        let sessions = Body { _ = c.view.state.sessions }
        c.state.sessions[0].activity = "Running"
        c.tracking.publish()
        XCTAssertFalse(goals.redrawn, "a session changed, not a goal")
        XCTAssertTrue(sessions.redrawn)
        let again = Body { _ = c.view.state.goals }
        c.state.goals![0].title = "Renamed"
        c.tracking.publish()
        XCTAssertTrue(goals.redrawn && again.redrawn)
    }

    @MainActor func testAChangeThatLeavesTheValueRedrawsNothing() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.goals = [Goal(managerID: "m", title: "One")]
        c.tracking.publish()
        let body = Body { _ = c.view.state.goals; _ = c.view.connection; _ = c.view.attention }
        c.objectWillChange.send()
        c.tracking.publish()
        XCTAssertFalse(body.redrawn, "a notification that changes nothing redraws nothing")
        c.connection = "Connected"
        c.tracking.publish()
        XCTAssertTrue(body.redrawn)
    }

    @MainActor func testAKeyedReadRedrawsOnlyForItsOwnSessionOrGoal() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        let a = session("A"), b = session("B")
        let one = Goal(managerID: "m", title: "One"), two = Goal(managerID: "m", title: "Two")
        c.state.sessions = [a, b]; c.state.goals = [one, two]
        c.tracking.publish()
        let readsA = Body { _ = c.view.session(a.id) }
        let readsOne = Body { _ = c.view.goal(one.id) }
        let asksTwo = Body { _ = c.view.hasGoal(two.id) }
        c.state.sessions[1].activity = "Running"
        c.state.goals![1].title = "Second"
        c.tracking.publish()
        XCTAssertFalse(readsA.redrawn, "another session changed")
        XCTAssertFalse(readsOne.redrawn, "another goal changed")
        XCTAssertFalse(asksTwo.redrawn, "the goal is still there")
        c.state.sessions[0].activity = "Running"
        c.state.goals![0].title = "First"
        c.state.goals!.remove(at: 1)
        c.tracking.publish()
        XCTAssertTrue(readsA.redrawn && readsOne.redrawn && asksTwo.redrawn)
        XCTAssertEqual(c.view.session(a.id)?.activity, "Running")
        XCTAssertFalse(c.view.hasGoal(two.id))
    }

    /// A second body that reads a keyed value after it changed, before the publish, mustn't
    /// leave the first body (which saw the old value) behind when the value changes back.
    @MainActor func testABodyThatSawAnOlderValueIsRedrawnEvenIfTheValueReturns() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        let a = session("A")
        c.state.sessions = [a]
        c.tracking.publish()
        let first = Body { _ = c.view.session(a.id) }
        c.state.sessions[0].activity = "Running"
        let second = Body { _ = c.view.session(a.id) }
        c.state.sessions[0].activity = "Idle"
        c.tracking.publish()
        XCTAssertTrue(first.redrawn && second.redrawn, "the second saw Running, which is gone")
    }

    /// A cached value (`needsYouItems`) tracks what it read for every body that gets it.
    @MainActor func testACachedValueTracksItsInputsForEveryReader() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        var goal = Goal(managerID: "m", title: "One"); goal.humanActions = ["Check"]
        c.state.goals = [goal]
        c.tracking.publish()
        let view = c.view
        let first = Body { _ = view.needsYouItems() }
        let second = Body { _ = view.needsYouItems() }
        let asks = Body { _ = view.hasNeedsYouItems() }
        c.state.goals![0].humanActions = []
        c.tracking.publish()
        XCTAssertTrue(first.redrawn && second.redrawn && asks.redrawn)
        XCTAssertTrue(c.view.needsYouItems().isEmpty)
    }

    /// A body that read a field of a view newer than the published one is redrawn when the
    /// field changes back before the publish, which then sees no change.
    @MainActor func testAFieldReadAheadOfThePublishIsRedrawnIfItChangesBack() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.sessions = [session("A")]
        c.tracking.publish()
        c.state.sessions[0].activity = "Running"
        let body = Body { _ = c.view.state.sessions }
        c.state.sessions[0].activity = "Idle"
        c.tracking.publish()
        XCTAssertTrue(body.redrawn, "it showed Running, which is gone")
    }

    /// A cached value first worked out where nothing is tracked (the projection's rebuild)
    /// still tracks its inputs for the bodies that get it.
    @MainActor func testACachedValueWorkedOutUntrackedTracksItsInputs() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        var goal = Goal(managerID: "m", title: "One"); goal.humanActions = ["Check"]
        c.state.goals = [goal]
        c.tracking.publish()
        XCTAssertEqual(c.tracking.untracked { c.view.needsYouItems().count }, 1)
        let body = Body { _ = c.view.needsYouItems() }
        c.state.goals![0].humanActions = []
        c.tracking.publish()
        XCTAssertTrue(body.redrawn)
    }

    /// A query is worked out again only when a field it read changed.
    @MainActor func testAQueryIsWorkedOutAgainOnlyWhenWhatItReadChanges() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.goals = [Goal(managerID: "m", title: "One")]
        c.state.sessions = [session("A")]
        c.tracking.publish()
        var computed = 0
        let count: (WorkspaceView) -> Int = { view in computed += 1; return view.state.goals?.count ?? 0 }
        let body = Body { _ = c.view.derived("goal count", "", count) }
        XCTAssertEqual(computed, 1)
        XCTAssertEqual(c.view.derived("goal count", "", count), 1)
        XCTAssertEqual(computed, 1, "the published view's value is kept")
        c.state.sessions[0].activity = "Running"
        c.tracking.publish()
        XCTAssertEqual(computed, 1, "it didn't read the sessions")
        c.state.goals![0].title = "Renamed"
        c.tracking.publish()
        XCTAssertEqual(computed, 2)
        XCTAssertFalse(body.redrawn, "there's still one goal")
        c.state.goals!.append(Goal(managerID: "m", title: "Two"))
        c.tracking.publish()
        XCTAssertTrue(body.redrawn)
    }

    /// Queries no body reads any more go: one host work asked outside a body, and one whose
    /// reader stopped reading it.
    @MainActor func testQueriesNoBodyReadsAreDropped() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        let saved = (ViewTracking.sweepAbove, ViewTracking.sweepEvery)
        ViewTracking.sweepAbove = 0; ViewTracking.sweepEvery = 0
        defer { (ViewTracking.sweepAbove, ViewTracking.sweepEvery) = saved }
        let a = session("A"), b = session("B")
        c.state.sessions = [a, b]
        c.tracking.publish()
        let first = Body { _ = c.view.session(a.id) }
        _ = c.view.session(b.id)
        XCTAssertEqual(c.tracking.derivedCount, 2)
        c.connection = "One"; c.tracking.publish()
        XCTAssertFalse(first.redrawn, "both were read since the last sweep")
        c.connection = "Two"; c.tracking.publish()
        XCTAssertTrue(first.redrawn, "a sweep asks the readers of what wasn't read lately")
        let again = Body { _ = c.view.session(a.id) }
        c.connection = "Three"; c.tracking.publish()
        XCTAssertEqual(c.tracking.derivedCount, 1, "nobody read B again")
        c.state.sessions[0].activity = "Running"
        c.tracking.publish()
        XCTAssertTrue(again.redrawn)
    }

    /// A view a body kept from before doesn't make it redraw over and over.
    @MainActor func testAnOldViewABodyKeptDoesNotLoop() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        let a = session("A")
        c.state.sessions = [a]
        c.tracking.publish()
        let old = c.view
        _ = Body { _ = c.view.session(a.id) }
        c.state.sessions[0].activity = "Running"
        c.tracking.publish()
        let body = Body { _ = old.session(a.id); _ = old.state.sessions }
        let publishes = c.tracking.publishes
        c.tracking.publish()
        XCTAssertEqual(c.tracking.publishes, publishes, "nothing is waiting to publish")
        XCTAssertFalse(body.redrawn)
    }

    /// Reads of the host itself rather than its view (drafts, triggers) redraw on any change.
    @MainActor func testReadsOfTheHostRedrawOnAnyChange() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        c.tracking.publish()
        let body = Body { _ = c.pendingTriggerCount }
        c.objectWillChange.send()
        c.tracking.publish()
        XCTAssertTrue(body.redrawn)
    }

    /// The sidebar's projection reads the view for itself: a body that has it apply
    /// doesn't come to depend on everything the rebuild read.
    @MainActor func testTheProjectionsReadsAreItsOwn() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.goals = [Goal(managerID: "m", title: "One")]
        c.state.sessions = [session("A")]
        let body = Body { c.projection.applyIfStale() }
        c.state.sessions[0].activity = "Running"
        c.tracking.publish()
        XCTAssertFalse(body.redrawn)
    }
}
