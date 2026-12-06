import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalHierarchyProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-hierarchy-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects"), meta = projects.appendingPathComponent("meta")
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("DATA \(root.path)")
        let front = try await c.createSession(projectID: meta.path, title: "Hierarchy QA front", workspace: meta.path, manager: true, readOnly: true)
        try await c.send(front, text: "Reply HIERARCHY_BASELINE only; no tools or other work.")
        try await waitFor("HIERARCHY_BASELINE", sessionID: front, coordinator: c)
        let parent = try c.updateGoal(managerID: front, args: ["title": "Native parent outcome", "human_actions": ["Review parent summary"], "detail": "Private read-only UI fixture. Preserve the parent summary action and unfinished subgoals. Only reconcile source-goal messages; do not create or dispatch any work, change files, or finish unrelated goals."])
        var children: [Goal] = [], managers: [String] = []
        for index in 0..<2 {
            let manager: String
            manager = try await c.createSession(projectID: meta.path, title: "Current hierarchy submanager", workspace: meta.path, manager: true, readOnly: true, parentID: front)
            managers.append(manager)
            try c.assignGoal(manager, goalID: parent.id, managerID: front, expectedRevision: 0)
            let title = "Child implementation plan \(index + 1)"
            try await c.send(manager, text: "Private read-only hierarchy test. Create exactly one goal titled '\(title)', with human_actions ['Approve child plan']. Set detail to: 'Private UI fixture. Acknowledge contextual user feedback and record CHILD_FEEDBACK_RECONCILED as evidence. Keep this goal active; do not create workers, execute commands or alter unrelated goals. After a reply, record the action Review clarified plan; after a completion click, clear the resolved action.' Your explicit assigned parent goal is \(parent.id). Omit parent_goal_id to exercise assigned-goal parentage. Return SUBGOAL_CREATED; no other work.")
            try await waitFor("SUBGOAL_CREATED", sessionID: manager, coordinator: c)
            guard let child = c.state.goals?.first(where: { $0.managerID == manager && $0.title == title }), child.parentGoalID == parent.id, child.parentLinkSource == "assigned_goal" else { throw YmuxError.message("Explicit assigned parent missing") }
            children.append(child)
            print("PASS current submanager creates explicit parent link without requiring a new tool field")
        }
        let nested = try c.updateGoal(managerID: managers[0], args: ["title": "Nested proof", "parent_goal_id": children[0].id, "human_actions": ["Approve nested proof"], "detail": "Private UI fixture. Preserve the review action; no commands, workers or other work."])
        guard nested.parentGoalID == children[0].id, c.goalRoots.count == 1, c.goalActionSources(c.state.goals!.first { $0.id == parent.id }!).count == 4 else { throw YmuxError.message("Recursive hierarchy/actions failed") }
        var questionWorkers: [String] = []
        for assigned in [true, false] {
            let started = try await c.client.call("thread/start", ["cwd": meta.path, "sandbox": "read-only", "approvalPolicy": "on-request"])
            var worker = Session(projectID: meta.path, title: assigned ? "Nested question worker" : "Unfiled question worker", workspace: meta.path, readOnly: true)
            worker.threadID = string(object(started["thread"])["id"]); worker.parentID = managers[0]; if assigned { worker.goalID = nested.id }
            c.state.sessions.append(worker); questionWorkers.append(worker.id)
            _ = try await c.client.call("turn/start", ["threadId": worker.threadID, "collaborationMode": ["mode": "plan", "settings": ["model": string(started["model"])]], "input": [["type": "text", "text": "Private UI test. Ask one request_user_input question: Blue or Green? Do not use other tools. After the answer reply HIERARCHY_QUESTION_OK."]]])
            try await awaitCondition("live hierarchy question", timeout: 90) { c.attention.contains { $0.sessionID == worker.id } }
            let parentNow = c.state.goals!.first { $0.id == parent.id }!
            guard assigned ? c.goalInputSessions(parentNow).contains(where: { $0.id == worker.id }) : c.unfiledInputSessions.contains(where: { $0.id == worker.id }) else { throw YmuxError.message("Live request was hidden") }
            let request = c.attention.first { $0.sessionID == worker.id }!
            var answers: Object = [:]
            for q in request.params["questions"] as? [Object] ?? [] { answers[string(q["id"])] = ["answers": ["Blue"]] }
            try await c.answer(request, response: ["answers": answers])
            try await waitFor("HIERARCHY_QUESTION_OK", sessionID: worker.id, coordinator: c)
        }
        print("PASS live descendant input rolls up to parent; live unfiled input remains separately visible; both answers resolve original sessions")
        let before = c.state.receipts.count
        try c.setGoalStatus(parent.id, status: "snoozed", until: Date().addingTimeInterval(600))
        do { try await c.send(questionWorkers[0], text: "Should not run"); throw YmuxError.message("Paused ancestor accepted dispatch") } catch {
            guard c.state.receipts.count == before else { throw error }
        }
        try c.sendGoalMessage(nested.id, text: "Held hierarchy feedback")
        guard (c.inboxResult(managers[0])["messages"] as? [Object] ?? []).allSatisfy({ string($0["text"]) != "Held hierarchy feedback" }) else { throw YmuxError.message("Ancestor pause exposed held feedback") }
        try c.setGoalStatus(parent.id, status: "active")
        guard (c.inboxResult(managers[0])["messages"] as? [Object] ?? []).contains(where: { string($0["text"]) == "Held hierarchy feedback" }) else { throw YmuxError.message("Resume lost feedback") }
        let heldIDs = (c.state.supervisorUpdates ?? []).filter { $0.goalID == nested.id && $0.kind == "Goal message" }.map(\.id)
        try c.acknowledgeInbox(managers[0], ids: heldIDs)
        print("PASS inherited pause blocks real dispatch before RPC and holds direct feedback until resume")
        let bindings = c.state.sessions.map { ($0.id, $0.threadID) }
        try await c.restartHost()
        guard bindings.allSatisfy({ id, tid in c.state.sessions.contains { $0.id == id && $0.threadID == tid } }), c.state.goals?.first(where: { $0.id == nested.id })?.parentGoalID == children[0].id else { throw YmuxError.message("Restart lost hierarchy identity") }
        _ = try c.updateGoal(managerID: managers[1], args: ["title": "Unfiled goal", "human_actions": ["Classify this goal"], "detail": "Private UI fixture; keep this action until the user classifies the relationship. No external work."])
        for i in c.state.goals!.indices { c.state.goals?[i].reviewState = "none" }
        c.state.supervisorUpdates = []
        try c.persist("probe.hierarchy_ready")
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("evidence.json"))
        print("GOAL HIERARCHY PROBE PASS \(root.path)")
    }
}
