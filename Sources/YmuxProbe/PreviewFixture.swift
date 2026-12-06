import Foundation
import YmuxCore

// Offline preview fixture for the next-ui branch (screenshots and evaluation). No model work.
extension Probe {
    @MainActor static func previewFixture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-preview-fixture-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path
        c.state.settings.executable = root.appendingPathComponent("offline-no-codex").path
        c.state.settings.claudeExecutable = root.appendingPathComponent("offline-no-claude").path
        let meta = try c.createProject(name: "00_meta", goal: "Route requests across projects")
        let ymux = try c.createProject(name: "48_ymux", goal: "Build a native macOS workspace for coding agents")
        let kepler = try c.createProject(name: "51_kepler_dashboard", goal: "Trust-layer metrics dashboard")
        let study = try c.createProject(name: "12_japanese_study", goal: "Daily Japanese reading practice")
        let travel = try c.createProject(name: "33_kyoto_trip", goal: "Plan a spring trip to Kyoto")
        c.discoverProjects()
        c.state.settings.metaProject = meta.id
        let opus = ModelChoice(provider: .claude, model: "claude-opus-5-5", effort: "xhigh")
        let sonnet = ModelChoice(provider: .claude, model: "claude-sonnet-5-5", effort: "medium")
        let sol = ModelChoice(provider: .codex, model: "gpt-6.1-sol", effort: "high")
        let luna = ModelChoice(provider: .codex, model: "gpt-6-luna", effort: "high")
        c.state.settings.modelCatalog = ModelCapability.codex([
            ["model": "gpt-6.1-sol", "displayName": "GPT-6.1 Sol", "supportedReasoningEfforts": [["reasoningEffort": "medium"], ["reasoningEffort": "high"], ["reasoningEffort": "xhigh"]], "defaultReasoningEffort": "high", "isDefault": true],
            ["model": "gpt-6-luna", "displayName": "GPT-6 Luna", "supportedReasoningEfforts": [["reasoningEffort": "high"], ["reasoningEffort": "xhigh"]], "defaultReasoningEffort": "high"]]) + ModelCapability.claude([
            ["value": "opus", "resolvedModel": "claude-opus-5-5", "displayName": "Opus", "supportedEffortLevels": ["medium", "high", "xhigh"]],
            ["value": "default", "resolvedModel": "claude-sonnet-5-5", "displayName": "Sonnet", "supportedEffortLevels": ["medium", "high", "xhigh"]]])
        c.state.settings.defaultModel = sol

        var top = Session(projectID: meta.id, title: "Goal manager", workspace: meta.id, manager: true)
        top.threadID = "t-top"; top.modelChoice = sol; top.lastOutcome = "completed"; top.latestOutput = "Routed 3 requests."
        c.state.sessions = [top]
        func goal(_ title: String, owner: Session, project: Project, detail: String) throws -> Goal {
            try c.updateGoal(managerID: owner.id, args: ["title": title, "detail": detail, "project_ids": [project.id]])
        }
        func rev(_ id: String) -> Int { c.state.goals!.first { $0.id == id }!.revision }
        func post(_ g: Goal, _ owner: String, _ args: Object) throws {
            var a = args; a["goal_id"] = g.id; a["expected_revision"] = rev(g.id)
            _ = try c.updateGoal(managerID: owner, args: a)
        }

        // 1. Agent-owned goal with a rich discussion, Claude owner running.
        var critiqueOwner = Session(projectID: ymux.id, title: "Owner · Critique the ymux UI", workspace: ymux.id, manager: true)
        critiqueOwner.threadID = "t-1"; critiqueOwner.modelChoice = opus; critiqueOwner.activity = "Running"; critiqueOwner.activeTurn = "turn-1"
        critiqueOwner.intent = "Read every SwiftUI surface, capture screenshots, write a critique."
        c.state.sessions.append(critiqueOwner)
        let critique = try goal("Let Claude Opus critique the UI of ymux", owner: critiqueOwner, project: ymux, detail: "The ymux app was mostly written by Codex. I'd be curious to let Opus go through all aspects of the current UI and give it an honest critique. What would it change if it were to rewrite this UI?")
        try post(critique, critiqueOwner.id, ["work_state": "agent", "ledger_message": "Starting. I'll read the SwiftUI sources, capture each surface from a disposable Dev fixture, and write the critique as a numbered project note."])
        try c.postGoalLedgerReply(critique.id, text: "Sounds good. Please cover the canvas too, and be honest — I won't be offended.")
        try c.acknowledgeInbox(critiqueOwner.id, ids: (c.state.supervisorUpdates ?? []).map(\.id))
        try post(critique, critiqueOwner.id, ["ledger_message": "## Progress\n\nCaptured **9 of 12** surfaces. First impressions:\n\n1. The sidebar mixes three navigation models.\n2. Status is encoded in five places with different colors.\n3. The discussion is a `WKWebView` with its own type scale.\n\n| Surface | Status |\n|---|---|\n| Discussion | captured |\n| Canvas | captured |\n| Settings | pending |\n\n```swift\nPicker(\"Workspace view\", selection: $middleView) { … }\n```\n\n> Sessions without terminals show a detached placeholder.", "artifacts": [["title": "Critique draft", "url": "https://github.com/yixunx/ymux/issues/94"]]])

        // 2. Your-action goal with Codex owner, workers and a subgoal waiting externally.
        var copyOwner = Session(projectID: ymux.id, title: "Owner · Terminal copy regression", workspace: ymux.id, manager: true)
        copyOwner.threadID = "t-2"; copyOwner.modelChoice = sol; copyOwner.lastOutcome = "completed"; copyOwner.latestOutput = "PR ready for review. Copy-on-select verified for drag and Shift-drag."
        copyOwner.intent = "Waiting for the user to review the fix."
        c.state.sessions.append(copyOwner)
        let copy = try goal("Fix terminal copy-on-select regression", owner: copyOwner, project: ymux, detail: "Drag-selecting text in the embedded terminal no longer copies to the clipboard since v0.55.")
        try post(copy, copyOwner.id, ["work_state": "agent", "ledger_message": "Reproduced on v0.56.0: selection release no longer emits the clipboard write. Dispatching two workers: one to bisect, one to write a regression harness."])
        try post(copy, copyOwner.id, ["work_state": "human", "human_actions": ["Review the fix in commit 9f3c2e1 and confirm drag-copy works on your machine", "Decide whether to ship as v0.57.1 or batch with the next release"], "ledger_message": "Fixed in **9f3c2e1**. The regression came from the Control-Return hotkey change consuming `mouseUp`.\n\n- Drag copy ✅\n- Shift-drag local selection ✅\n- ⌘C ✅\n\nPlease review and decide on release timing."])
        var bisect = Session(projectID: ymux.id, title: "Bisect copy-on-select regression between v0.54 and v0.56", workspace: "/Users/me/git/ymux", manager: false)
        bisect.threadID = "t-3"; bisect.modelChoice = luna; bisect.lastOutcome = "completed"; bisect.latestOutput = "First bad commit: 06b37b1"; bisect.parentID = copyOwner.id; bisect.goalID = copy.id; bisect.unread = true
        var harness = Session(projectID: ymux.id, title: "Regression harness", workspace: "/Users/me/git/ymux", manager: false)
        harness.threadID = "t-4"; harness.modelChoice = sonnet; harness.activity = "Running"; harness.activeTurn = "turn-4"; harness.parentID = copyOwner.id; harness.goalID = copy.id
        var reviewer = Session(projectID: ymux.id, title: "Code review", workspace: "/Users/me/git/ymux", manager: false)
        reviewer.threadID = "t-5"; reviewer.modelChoice = opus; reviewer.lastOutcome = "completed"; reviewer.latestOutput = "LGTM"; reviewer.parentID = copyOwner.id; reviewer.goalID = copy.id
        c.state.sessions += [bisect, harness, reviewer]

        // 3. External wait goal.
        var auditOwner = Session(projectID: kepler.id, title: "Owner · Dashboard data refresh", workspace: kepler.id, manager: true)
        auditOwner.threadID = "t-6"; auditOwner.modelChoice = sol; auditOwner.lastOutcome = "completed"
        c.state.sessions.append(auditOwner)
        let audit = try goal("Refresh Q4 trust metrics once the warehouse export lands", owner: auditOwner, project: kepler, detail: "Rebuild the dashboard numbers from the Q4 export.")
        try post(audit, auditOwner.id, ["work_state": "external", "external_checks": [["condition": "Q4 warehouse export is published", "check_method": "List the export bucket for q4/ manifest", "next_check_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(7200))]], "ledger_message": "The Q4 export isn't published yet. I'll check the bucket again in two hours."])

        // 4. Subgoal of goal 2.
        var subOwner = Session(projectID: ymux.id, title: "Owner · Verify on macOS 27 beta", workspace: ymux.id, manager: true)
        subOwner.threadID = "t-7"; subOwner.modelChoice = luna; subOwner.activity = "Running"; subOwner.activeTurn = "turn-7"; subOwner.parentID = copyOwner.id
        c.state.sessions.append(subOwner)
        let sub = try goal("Verify copy fix on macOS 27 beta", owner: subOwner, project: ymux, detail: "Re-run the harness on the beta VM.")
        try post(sub, subOwner.id, ["work_state": "agent", "ledger_message": "Booting the beta VM."])

        // 5. Japanese study, agent idle, waiting for updates.
        var jpOwner = Session(projectID: study.id, title: "Owner · Weekly reading set", workspace: study.id, manager: true)
        jpOwner.threadID = "t-8"; jpOwner.modelChoice = sonnet; jpOwner.lastOutcome = "completed"; jpOwner.latestOutput = "Drafted 12 cards."
        c.state.sessions.append(jpOwner)
        let jp = try goal("Prepare this week's NHK Easy reading set and Anki cards", owner: jpOwner, project: study, detail: "Five articles, vocabulary cards.")
        try post(jp, jpOwner.id, ["work_state": "human", "human_actions": ["Pick 5 of the 9 candidate articles"], "ledger_message": "Here are nine candidate articles. Pick five and I'll make cards."])

        // 6. Snoozed and done goals.
        var tripOwner = Session(projectID: travel.id, title: "Owner · Kyoto itinerary", workspace: travel.id, manager: true)
        tripOwner.threadID = "t-9"; tripOwner.modelChoice = sonnet; tripOwner.lastOutcome = "completed"
        c.state.sessions.append(tripOwner)
        let trip = try goal("Draft a 5-day Kyoto itinerary for cherry blossom season", owner: tripOwner, project: travel, detail: "Late March.")
        try post(trip, tripOwner.id, ["work_state": "agent", "ledger_message": "Draft itinerary attached."])
        let ship = try goal("Ship v0.57.0", owner: copyOwner, project: ymux, detail: "Release open actions list.")
        try post(ship, copyOwner.id, ["ledger_message": "Released and installed v0.57.0.", "completion_evidence": "Notarized; Gatekeeper accepted."])

        // Standalone session.
        var scratch = Session(projectID: kepler.id, title: "Scratch: SQL for retention cohort", workspace: kepler.id, manager: false)
        scratch.standalone = true; scratch.threadID = "t-10"; scratch.modelChoice = sol; scratch.lastOutcome = "completed"
        c.state.sessions.append(scratch)

        try c.acknowledgeInbox(critiqueOwner.id, ids: (c.state.supervisorUpdates ?? []).map(\.id))
        for i in c.state.goals!.indices {
            let id = c.state.goals![i].id
            let owner = c.state.sessions.first { $0.id == c.state.goals![i].managerID }!
            c.state.goals![i].coordinatorGeneration = 1
            c.state.goals![i].originManagerID = top.id
            c.state.goals![i].parentLinkSource = "explicit"
            if let s = c.state.sessions.firstIndex(where: { $0.id == owner.id }), owner.id != copyOwner.id || id == copy.id {
                c.state.sessions[s].coordinatorGoalID = id; c.state.sessions[s].coordinatorGeneration = 1; c.state.sessions[s].goalID = nil
                if c.state.sessions[s].parentID == nil { c.state.sessions[s].parentID = top.id }
            }
            if id == sub.id { c.state.goals![i].parentGoalID = copy.id }
            if id == ship.id { c.state.goals![i].status = "done"; c.state.goals![i].completedAt = Date().addingTimeInterval(-86400) }
            if id == trip.id { c.state.goals![i].status = "snoozed"; c.state.goals![i].snoozedUntil = Date().addingTimeInterval(86400 * 30) }
        }
        let ui = WorkspaceUIState(model: c)
        ui.selectGoal(critique.id)
        ui.selectedID = critiqueOwner.id
        try c.persist("probe.preview_fixture")
        print("NATIVE_DATA " + c.directory.path)
        print("GOALS " + [critique.id, copy.id, audit.id, sub.id, jp.id].joined(separator: " "))
    }
}
