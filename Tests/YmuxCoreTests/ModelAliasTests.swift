import XCTest
@testable import YmuxCore

/// #503: Claude Code's `initialize` lists aliases, not models. When an alias moves to a newer model,
/// the older ID leaves the list though Claude Code still runs it.
final class ModelAliasTests: XCTestCase {
    static let all = ["low", "medium", "high", "xhigh", "max"]
    func row(_ value: String, _ model: String, _ efforts: [String] = all) -> Object {
        ["value": value, "displayName": value.capitalized, "resolvedModel": model, "supportedEffortLevels": efforts]
    }
    /// 2.1.353, then 2.1.354, which moved `opus` and `sonnet` to the 5.6 models (and here dropped Haiku's max).
    lazy var oldRows = [row("default", "claude-opus-5-5"), row("opus", "claude-opus-5-5"), row("fable", "claude-fable-5-2"), row("sonnet", "claude-sonnet-5-5"), row("haiku", "claude-haiku-5-5", ["low", "medium", "high", "max"])]
    lazy var newRows = [row("default", "claude-opus-5-6"), row("opus", "claude-opus-5-6"), row("fable", "claude-fable-5-2"), row("sonnet", "claude-sonnet-5-6"), row("haiku", "claude-haiku-5-5", ["low", "medium", "high"])]
    func claude(_ model: String, _ effort: String) -> ModelChoice { ModelChoice(provider: .claude, model: model, effort: effort) }

    /// A Coordinator whose `claude` answers `initialize` with what `answer(_:)` last wrote.
    @MainActor private func fixture() throws -> (c: Coordinator, root: URL, answer: ([Object]) throws -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-model-aliases-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/alpha"), withIntermediateDirectories: true)
        let reply = root.appendingPathComponent("initialize.json"), cli = root.appendingPathComponent("claude")
        try "#!/bin/sh\nread request\ncat \(CodexHost.quote(reply.path))\necho\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let answer: ([Object]) throws -> Void = { rows in
            let body: Object = ["type": "control_response", "response": ["subtype": "success", "request_id": "ymux-catalog", "response": ["models": rows]]]
            try JSONSerialization.data(withJSONObject: body).write(to: reply)
        }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.claudeExecutable = cli.path; c.state.settings.piExecutable = "/nonexistent/pi"; c.state.settings.executable = "/nonexistent/codex"
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        return (c, root, answer)
    }
    @MainActor func models(_ c: Coordinator) -> [String] { (c.state.settings.modelCatalog ?? []).map { $0.model + ($0.isRetained ? " (retained)" : "") } }

    // MARK: 1. Keeping the models settings and work still name

    @MainActor func testAMovedAliasKeepsTheModelsThatAreStillUsedAcrossRestartsUntilNothingNamesThem() async throws {
        let (c, root, answer) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try answer(oldRows); await c.refreshModelCatalog()
        XCTAssertEqual(models(c), ["claude-opus-5-5", "claude-fable-5-2", "claude-sonnet-5-5", "claude-haiku-5-5"])
        // The issue's settings: the default and the allowlist name the 5.5 models.
        c.state.settings.defaultModel = claude("claude-opus-5-5", "xhigh")
        c.state.settings.allowedModels = ["claude-opus-5-5", "claude-sonnet-5-5"].flatMap { m in Self.all.map { claude(m, $0) } }
        try c.persist("test")

        try answer(newRows); await c.refreshModelCatalog()
        XCTAssertEqual(models(c), ["claude-opus-5-6", "claude-fable-5-2", "claude-sonnet-5-6", "claude-haiku-5-5", "claude-opus-5-5 (retained)", "claude-sonnet-5-5 (retained)"])
        let opus = try XCTUnwrap(c.state.settings.modelCatalog?.first { $0.model == "claude-opus-5-5" })
        XCTAssertEqual(opus.efforts, Self.all, "its efforts are the ones last known"); XCTAssertFalse(opus.isDefault)
        XCTAssertEqual(c.defaultModelChoice, claude("claude-opus-5-5", "xhigh"), "the default still starts work")
        XCTAssertNil(c.errorMessage, "nothing to warn about: the default still works")

        // A restart reads the saved catalog, marks included, and the next refresh keeps them.
        let saved = try Store.readOnlySnapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(saved.settings.modelCatalog, c.state.settings.modelCatalog)
        let before = models(c)
        c.state = saved; c.state.settings.claudeExecutable = saved.settings.claudeExecutable
        await c.refreshModelCatalog()
        XCTAssertEqual(models(c), before)
        let reloaded = c

        // Nothing names Sonnet 5.5 any more: it goes at the next refresh.
        reloaded.state.settings.allowedModels = reloaded.state.settings.allowedModels?.filter { $0.model != "claude-sonnet-5-5" }
        await reloaded.refreshModelCatalog()
        XCTAssertEqual(models(reloaded), ["claude-opus-5-6", "claude-fable-5-2", "claude-sonnet-5-6", "claude-haiku-5-5", "claude-opus-5-5 (retained)"])

        // Listed again (an environment variable pins the alias back, say): no longer marked.
        try answer(oldRows); await reloaded.refreshModelCatalog()
        XCTAssertEqual(models(reloaded), ["claude-opus-5-5", "claude-fable-5-2", "claude-sonnet-5-5", "claude-haiku-5-5"])
    }

    /// Every place that names a model keeps it: settings, scheduled goals, open goals, unarchived
    /// sessions (lead or worker) and local tasks being run. Archived sessions and done goals don't.
    @MainActor func testEveryReferenceKeepsAModel() throws {
        var s = Snapshot()
        func names(_ edit: (inout Snapshot) -> Void) -> Set<String> { var copy = s; edit(&copy); return copy.referencedModels(.claude) }
        XCTAssertEqual(s.referencedModels(.claude), [])
        XCTAssertEqual(names { $0.settings.defaultModel = claude("a", "high") }, ["a"])
        XCTAssertEqual(names { $0.settings.quickChatModel = claude("b", "high") }, ["b"])
        XCTAssertEqual(names { $0.settings.sideChatModel = claude("c", "high") }, ["c"])
        XCTAssertEqual(names { $0.settings.allowedModels = [claude("d", "high"), ModelChoice(provider: .codex, model: "x", effort: "low")] }, ["d"])
        XCTAssertEqual(names { $0.settings.clientModels = ClientModelSettings(disabled: [], defaultModel: claude("e", "low")) }, ["e"], "a remote host keeps its Mac's default")
        var scheduled = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: Date())); scheduled.modelChoice = claude("f", "low")
        XCTAssertEqual(names { $0.scheduledGoals = [scheduled] }, ["f"])
        var goal = Goal(managerID: "", title: "G"); goal.ownerModelChoice = claude("g", "low"); goal.ownerReplacementModelChoice = claude("h", "low")
        XCTAssertEqual(names { $0.goals = [goal] }, ["g", "h"])
        goal.status = "done"
        XCTAssertEqual(names { $0.goals = [goal] }, [])
        var worker = Session(projectID: "p", title: "w", workspace: "/tmp"); worker.modelChoice = claude("i", "low")
        var archived = worker; archived.modelChoice = claude("j", "low"); archived.archived = true
        XCTAssertEqual(names { $0.sessions = [worker, archived] }, ["i"])
        var run = LocalTaskRun(hostID: "h", hostName: "H", taskID: "t", remoteGoalID: "g", remoteGoalTitle: "G", title: "T", stage: .claiming); run.model = claude("k", "low")
        var delivered = run; delivered.taskID = "u"; delivered.stage = .delivered; delivered.model = claude("l", "low")
        XCTAssertEqual(names { $0.localTaskRuns = [run, delivered] }, ["k"])
        s.settings.defaultModel = ModelChoice(provider: .codex, model: "codex-only", effort: "low")
        XCTAssertEqual(s.referencedModels(.codex), ["codex-only"])
    }

    // MARK: 2. Warning about settings that name a model the catalog lost

    @MainActor func testARefreshSaysWhichSettingsNameAModelThatCantStartWorkOncePerProblem() async throws {
        let (c, root, answer) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try answer(oldRows); await c.refreshModelCatalog()
        c.state.settings.allowedModels = c.state.settings.modelCatalog!.flatMap(\.choices)
        c.state.settings.quickChatModel = claude("claude-opus-5-5", "high")
        var digest = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: Date().addingTimeInterval(86400))); digest.title = "Weekly digest"; digest.modelChoice = claude("claude-haiku-5-5", "max")
        c.state.scheduledGoals = [digest]
        XCTAssertEqual(c.view.modelSettingProblems, [])

        // Opus 5.5 and Sonnet 5.5 stay (Quick chat and the allowlist name them); Haiku's max is gone.
        try answer(newRows)
        let problems = await c.refreshModelCatalogReportingFailures()
        let digestProblem = "Scheduled goal “Weekly digest” uses Claude Code · claude-haiku-5-5 · max, which no longer supports effort max. Choose another model in Scheduled."
        XCTAssertEqual(problems, [digestProblem, "Allowed model Claude Code · claude-haiku-5-5 (max) is no longer offered. Enable another in Settings → Models."])
        XCTAssertEqual(c.errorMessage, problems.joined(separator: "\n"), "shown with the existing refresh alert")
        XCTAssertTrue(models(c).contains("claude-sonnet-5-5 (retained)"), "the allowlist names it, so it stays")

        // The next refresh finds the same problem: it's listed, but the alert doesn't repeat it.
        c.errorMessage = nil
        let again = await c.refreshModelCatalogReportingFailures()
        XCTAssertEqual(again, [digestProblem], "the allowlist's loss is said once, when the refresh took it"); XCTAssertNil(c.errorMessage)

        // Settings → Models' explicit refresh lists this Mac's problems with the hosts' results.
        // There the settings problems are listed already; the results add only what else went wrong.
        let none = await c.refreshModelCapabilities()
        XCTAssertEqual(none, [])
        // A model the allowlist names stays when it's no longer listed, but not efforts it lost.
        try answer(newRows.dropLast() + [row("haiku", "claude-haiku-5-5", ["low"])])
        let results = await c.refreshModelCapabilities()
        XCTAssertEqual(results.map(\.id), ["local"]); XCTAssertEqual(results.first?.outcome, .failed)
        XCTAssertEqual(try XCTUnwrap(results.first).message, "This Mac: Allowed model Claude Code · claude-haiku-5-5 (medium, high) is no longer offered. Enable another in Settings → Models.")
    }

    /// Any provider: a Codex default the catalog lost, a turned-off Quick chat model, and allowed
    /// choices a refresh took away.
    @MainActor func testProblemsForAnyProvider() throws {
        let (c, root, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let kept = ModelCapability(provider: .codex, model: "gpt-new", name: "", efforts: ["low", "high"], defaultEffort: "low", isDefault: true)
        let gone = ModelCapability(provider: .codex, model: "gpt-old", name: "", efforts: ["low"], defaultEffort: "low", isDefault: false)
        c.state.settings.modelCatalog = [kept]
        c.state.settings.allowedModels = [ModelChoice(provider: .codex, model: "gpt-new", effort: "low")]
        c.state.settings.defaultModel = ModelChoice(provider: .codex, model: "gpt-old", effort: "low")
        c.state.settings.quickChatModel = ModelChoice(provider: .codex, model: "gpt-new", effort: "high")
        XCTAssertEqual(c.view.modelSettingProblems, [
            "The default model, Codex · gpt-old · low, is no longer offered by Codex. Choose another in Settings → Models.",
            "The Quick chat model, Codex · gpt-new · high, isn't enabled in Settings → Models, so Quick chat uses the default. Choose another in Quick chat.",
        ])
        XCTAssertEqual(Coordinator.droppedAllowedModels(gone.choices + [ModelChoice(provider: .codex, model: "gpt-new", effort: "low")], before: [kept, gone], after: [kept]),
                       ["Allowed model Codex · gpt-old (low) is no longer offered. Enable another in Settings → Models."])
        // A lead that falls back to the default says which model is missing, not that Codex is.
        XCTAssertThrowsError(try c.resolveModel(nil)) { XCTAssertTrue($0.localizedDescription.hasPrefix("The default model, Codex · gpt-old · low, is no longer offered by Codex."), $0.localizedDescription) }
    }

    // MARK: 3. A Claude turn's API error

    func testAPIErrorSummaryKeepsTheErrorNameAndModel() {
        let short = "API Error: 401 Please run /login"
        XCTAssertEqual(ClaudeTurnHistory.apiErrorSummary(short), short)
        let gateway = "API Error: 400 {\"errorCode\":\"INVALID_ARGUMENT\",\"message\":\"" + String(repeating: "The request was rejected by the gateway. ", count: 10)
            + "\",\"errorName\":\"gateway.v1:ModelNotSupported\",\"parameters\":{\"model\":\"claude-opus-5-6\",\"region\":\"x\"}}"
        let summary = ClaudeTurnHistory.apiErrorSummary(gateway)
        XCTAssertTrue(summary.hasPrefix("API Error: 400 {\"errorCode\":\"INVALID_ARGUMENT\""))
        XCTAssertTrue(summary.hasSuffix("… (errorName: gateway.v1:ModelNotSupported; model: claude-opus-5-6)"), summary)
        XCTAssertLessThan(summary.count, 400)
    }
}
