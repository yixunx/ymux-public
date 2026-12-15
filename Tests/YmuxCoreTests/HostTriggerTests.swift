import XCTest
@testable import YmuxCore
import YmuxProtocol

/// Triggers over the wire: the phone and a remote Mac list them with `trigger.list`, approve or
/// reject exactly the version they showed with `trigger.decide`, and Run once a version.
@MainActor final class HostTriggerTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private func fixture() throws -> (c: Coordinator, service: HostService, lead: Session, goalID: String, file: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-triggers-" + UUID().uuidString)
        roots.append(dir)
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        c.systemFullyAwake = { false }
        var lead = Session(projectID: dir.path, title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        var goal = Goal(managerID: lead.id, title: "Ship 2.0 after the release"); goal.automaticOwner = true; goal.coordinatorGeneration = 1
        goal.projectIDs = [dir.path]
        lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1
        c.state.sessions = [lead]; c.state.goals = [goal]
        try c.persist()
        let file = dir.appendingPathComponent("lines.txt"); try "release 1.0\n".write(to: file, atomically: true, encoding: .utf8)
        return (c, HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9"), lead, goal.id, file)
    }
    private func connected(_ service: HostService) async throws -> HostClient {
        let pipe = MemoryPipe(); pipes.append(pipe)
        service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient(timeout: 10)
        try await client.connect(pipe.client)
        return client
    }
    private func propose(_ c: Coordinator, _ lead: Session, file: URL, extra: String = "") throws -> String {
        string(try c.proposeTrigger(lead, args: ["id": "file.lines", "title": "Lines of a file", "description": "Each line of a file",
                                                  "params": [["name": "prefix", "type": "string", "default": ""]],
                                                  "script": "#!/bin/sh\n\(extra)cat '\(file.path)'\n"])["version"])
    }

    func testTheListCarriesVersionsScriptsAndWaits() async throws {
        let (c, service, lead, goalID, file) = try fixture()
        let first = try propose(c, lead, file: file)
        try c.decideTrigger(id: "file.lines", version: first, decision: .approve)
        let second = try propose(c, lead, file: file, extra: "echo changed\n")
        var check = GoalCheck(condition: "A release ships", method: "-", nextCheck: Date().addingTimeInterval(3600))
        check.trigger = TriggerWait(name: "file.lines", args: ["prefix": .string("")], everySeconds: 600, watch: LineWatch(armedAt: Date()))
        c.state.goals?[0].checks = [check]
        let client = try await connected(service)
        let supported = await client.supports(.triggers)
        XCTAssertTrue(supported)
        let list = try await client.triggers()
        XCTAssertEqual(list.triggers.map(\.id), ["github.pr", "github.issues", "file.lines"])
        XCTAssertEqual(list.pendingCount, 1)
        let trigger = try XCTUnwrap(list.triggers.last)
        XCTAssertEqual(trigger.versions.map(\.status), ["approved", "pending"])
        XCTAssertEqual(trigger.pending?.version, second); XCTAssertEqual(trigger.approved?.version, first)
        XCTAssertEqual(trigger.base(for: trigger.pending!)?.version, first, "the card diffs against the approved version")
        XCTAssertTrue(trigger.pending?.script?.contains("echo changed") == true)
        XCTAssertEqual(trigger.pending?.proposedByGoalTitle, "Ship 2.0 after the release")
        XCTAssertEqual(trigger.pending?.params.first?.summary, "prefix (string, default )")
        let wait = try XCTUnwrap(trigger.waits.first)
        XCTAssertEqual(wait.goalID, goalID); XCTAssertEqual(wait.condition, "A release ships"); XCTAssertEqual(wait.approval, "approved")
        XCTAssertEqual(wait.status, "waiting_for_first_poll"); XCTAssertEqual(wait.args["prefix"], .string(""))
        XCTAssertNil(list.triggers[0].versions.first?.script); XCTAssertEqual(list.triggers[0].versions.first?.status, "builtin")
        XCTAssertEqual(HostAPI.triggerLink(URL(string: TriggerVersion.link(id: "file.lines", version: second))!)?.version, second)
    }

    func testApprovingTheLastRequestReturnsAHostGoalToBackground() async throws {
        let (c, service, lead, id, file) = try fixture()
        c.state.goals![0].background = true
        let version = try propose(c, lead, file: file)
        let check: Object = ["condition": "Release", "check_method": "Read file", "trigger": ["name": "file.lines"],
                             "next_check_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))]
        _ = try c.updateGoal(managerID: lead.id, args: ["goal_id": id, "expected_revision": c.state.goals![0].revision,
                                                       "work_state": "human", "external_checks": [check]])
        let client = try await connected(service)
        let pending = await client.goals[id]
        XCTAssertEqual(pending?.phase, "needsYou")
        XCTAssertEqual(pending?.needsYouCount, 1)
        _ = try await client.decideTrigger(id: "file.lines", version: version, decision: "approve")
        try await client.watch(id)
        let detail = await client.details[id]
        XCTAssertEqual(detail?.workState, "external")
        XCTAssertEqual(detail?.summary.humanActions, [])
        XCTAssertEqual(detail?.summary.needsYouCount, 0)
        XCTAssertEqual(detail?.summary.phase, "waiting")
        XCTAssertEqual(detail?.summary.inBackground, true)
        XCTAssertEqual(c.state.goals![0].reviewState, "none")
    }

    func testDecisionsNameTheExactVersionAndRepeatAsDuplicates() async throws {
        let (c, service, lead, goalID, file) = try fixture()
        let version = try propose(c, lead, file: file)
        XCTAssertEqual(c.state.goals?[0].humanActions.count, 1)
        let client = try await connected(service)
        // Another version, a prefix, or a decision the state doesn't allow is refused.
        for (v, decision) in [(String(repeating: "f", count: 64), "approve"), (String(version.prefix(8)), "approve"), (version, "revoke"), (version, "maybe")] {
            do { _ = try await client.decideTrigger(id: "file.lines", version: v, decision: decision); XCTFail("\(v) \(decision)") } catch {}
        }
        XCTAssertEqual(c.pendingTriggerVersion("file.lines")?.version, version)
        let request = UUID().uuidString
        let approved = try await client.decideTrigger(id: "file.lines", version: version, decision: "approve", requestID: request)
        XCTAssertEqual(approved.outcome, "approved"); XCTAssertFalse(approved.duplicate)
        XCTAssertEqual(c.approvedTriggerVersion("file.lines")?.version, version)
        XCTAssertEqual(c.state.goals?.first { $0.id == goalID }?.humanActions, [])
        let again = try await client.decideTrigger(id: "file.lines", version: version, decision: "approve", requestID: request)
        XCTAssertTrue(again.duplicate)

        // Reject with a reason reaches the lead.
        let edited = try propose(c, lead, file: file, extra: "echo debug\n")
        let rejected = try await client.decideTrigger(id: "file.lines", version: edited, decision: "reject", reason: "No debug output")
        XCTAssertEqual(rejected.outcome, "rejected")
        XCTAssertTrue(c.state.goals?[0].reviewEvents?.last?.reason.contains("Reason: No debug output") == true)
        XCTAssertEqual(c.triggerVersion(id: "file.lines", version: edited)?.reason, "No debug output")
    }

    /// The approval card's diff: what a pending version changes against the approved one, over
    /// the manifest's settings and the script, so a changed setting shows as well as a changed line.
    func testTheCardDiffsSettingsAndScript() async throws {
        let (c, service, lead, _, file) = try fixture()
        let first = try propose(c, lead, file: file)
        try c.decideTrigger(id: "file.lines", version: first, decision: .approve)
        _ = try propose(c, lead, file: file, extra: "echo changed\n")
        let client = try await connected(service)
        let list = try await client.triggers()
        let trigger = try XCTUnwrap(list.triggers.last)
        let pending = try XCTUnwrap(trigger.pending), base = try XCTUnwrap(trigger.base(for: pending))
        let diff = HostAPI.diff(from: base.reviewLines, to: pending.reviewLines)
        XCTAssertEqual(diff.filter { $0.kind != .kept }.map { $0.kind.rawValue + $0.text }, ["+echo changed"])
        XCTAssertTrue(diff.contains(.init(.kept, "#!/bin/sh")) && diff.contains(.init(.kept, "script:")) && diff.contains { $0.text.hasPrefix("every_seconds: ") }, diff.map(\.text).joined(separator: "\n"))
        XCTAssertEqual(HostAPI.diff(from: ["a", "b", "c"], to: ["a", "x", "c", "d"]).map { $0.kind.rawValue + $0.text }, [" a", "-b", "+x", " c", "+d"])
    }

    func testOnlyTheReviewedEnvironmentRunsAndTheListShowsEachVersion() async throws {
        let (c, service, lead, _, _) = try fixture()
        let name = "FIXTURE_469_VAR", other = "FIXTURE_469_OTHER"
        setenv(name, "demo", 1); setenv(other, "other", 1)
        defer { unsetenv(name); unsetenv(other) }
        var proposal: Object = ["id": "host.test", "title": "Host", "description": "Check host", "script": """
        #!/bin/sh
        test -z "$FIXTURE_469_OTHER" || exit 8
        if test "$FIXTURE_469_VAR" = demo; then echo present; else echo absent; fi
        """]
        let first = string(try c.proposeTrigger(lead, args: proposal)["version"])
        try c.decideTrigger(id: "host.test", version: first, decision: .approve)
        proposal["env"] = [name]
        let second = string(try c.proposeTrigger(lead, args: proposal)["version"])
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(c.approvedTriggerVersion("host.test")?.version, first)
        let tool = try XCTUnwrap(c.triggerListInfo("host.test", includeScript: false))
        XCTAssertEqual(tool["env"] as? [String], [name])
        XCTAssertEqual((tool["versions"] as? [Object])?.compactMap { $0["env"] as? [String] }, [[], [name]])

        // A client without the env capability cannot approve or try the pending version blindly.
        service.withheldFeatures = [HostAPI.Feature.triggerEnv.rawValue]
        let legacy = try await connected(service)
        let oldRun = try await legacy.runTriggerOnce(.init(id: "host.test", version: first))
        XCTAssertEqual(oldRun.lines, ["absent"])
        let request = HostAPI.TriggerRunOnce(id: "host.test", version: second)
        do { _ = try await legacy.runTriggerOnce(request); XCTFail("legacy Run once") }
        catch { XCTAssertTrue(error.localizedDescription.contains("review the host variables")) }
        do { _ = try await legacy.decideTrigger(id: "host.test", version: second, decision: "approve"); XCTFail("legacy approval") }
        catch { XCTAssertTrue(error.localizedDescription.contains("review the host variables")) }

        service.withheldFeatures = []
        let client = try await connected(service)
        let listing = try await client.triggers()
        let trigger = try XCTUnwrap(listing.triggers.last)
        let card = try XCTUnwrap(trigger.pending), base = try XCTUnwrap(trigger.base(for: card))
        XCTAssertEqual(card.env, [name])
        XCTAssertEqual(HostAPI.diff(from: base.reviewLines, to: card.reviewLines).filter { $0.kind != .kept }, [.init(.added, "env: " + name)])
        let run = try await client.runTriggerOnce(request)
        XCTAssertEqual(run.lines, ["present"])
        XCTAssertEqual(c.pendingTriggerVersion("host.test")?.version, second)
        _ = try await client.decideTrigger(id: "host.test", version: second, decision: "approve")
        XCTAssertEqual(c.approvedTriggerVersion("host.test")?.version, second)
        proposal["env"] = []
        _ = try c.proposeTrigger(lead, args: proposal)
        XCTAssertEqual(c.pendingTriggerVersion("host.test")?.version, first, "removing access needs a decision too")
    }

    func testRunOnceShowsTheLinesOrTheFailure() async throws {
        let (c, service, lead, _, file) = try fixture()
        let version = try propose(c, lead, file: file, extra: "echo \"prefix $(cat)\"\n")
        let client = try await connected(service)
        let run = try await client.runTriggerOnce(HostAPI.TriggerRunOnce(id: "file.lines", version: version, args: ["prefix": .string("p1")]))
        XCTAssertNil(run.error); XCTAssertEqual(run.lines, [#"prefix {"prefix":"p1"}"#, "release 1.0"])
        do { _ = try await client.runTriggerOnce(HostAPI.TriggerRunOnce(id: "file.lines", version: version, args: ["other": .number(1)])); XCTFail("unknown args are refused") }
        catch { XCTAssertTrue(error.localizedDescription.contains("doesn't take other"), error.localizedDescription) }
        try FileManager.default.removeItem(at: file)
        let failed = try await client.runTriggerOnce(HostAPI.TriggerRunOnce(id: "file.lines", version: version))
        XCTAssertEqual(failed.lines, []); XCTAssertTrue(failed.error?.hasPrefix("Exited with status 1: ") == true, failed.error ?? "")
        XCTAssertTrue(c.triggerVersion(id: "file.lines", version: version)?.status == .pending, "Run once doesn't approve")
    }
}
