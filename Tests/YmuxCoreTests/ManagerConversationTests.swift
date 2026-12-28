import XCTest
@testable import YmuxCore

final class ManagerConversationTests: XCTestCase {
    @MainActor private func workspace() throws -> Coordinator {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try Coordinator(directory: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var first = Session(projectID: "meta", title: "Goal manager", workspace: root.path, manager: true)
        first.threadID = "first"
        c.state.sessions = [first]
        c.recordDiscussionUserMessage(first.id, text: "Kyoto")
        return c
    }

    @MainActor func testNewRestoreOrderAndDiscard() async throws {
        let c = try workspace(), first = try XCTUnwrap(c.topManager)
        let second = try c.newManagerConversation()
        XCTAssertTrue(c.view.goalManager(second)?.isNewManagerConversation == true)
        XCTAssertEqual(try c.newManagerConversation(), second)
        XCTAssertEqual(c.view.recentManager?.id, second)
        XCTAssertEqual(c.view.managerLabel(first.id), "Goal manager (Kyoto)")
        XCTAssertEqual(c.view.managerLabel(second), "Goal manager (New conversation)")
        XCTAssertThrowsError(try c.assignManager(second, parentID: first.id, expectedRevision: 0))
        try c.renameManagerConversation(second, name: "E-readers")
        c.useManagerConversation(first.id)
        XCTAssertEqual(c.view.managerDescription(second), "E-readers")
        XCTAssertEqual(c.view.goalManagers.map(\.id), [first.id, second])
        try await c.closeManagerConversation(second)
        XCTAssertEqual(c.view.managerLabel(first.id), "Goal manager")
        XCTAssertNil(c.view.session(second))
        let past = try await c.pastSessions(.goalManager)
        XCTAssertTrue(past.isEmpty)
        do { try await c.closeManagerConversation(first.id); XCTFail("Closed the last conversation") } catch {}
        XCTAssertEqual(c.view.goalManagers.map(\.id), [first.id])
    }

    @MainActor func testExplicitManagerRecipientWinsOverParentAndGoalOrigin() async throws {
        let c = try workspace(), first = try XCTUnwrap(c.topManager)
        let second = try c.newManagerConversation()
        var worker = Session(projectID: "meta", title: "Worker", workspace: c.directory.path)
        var sub = Session(projectID: "meta", title: "Sub-manager", workspace: c.directory.path, manager: true)
        var lead = Session(projectID: "meta", title: "Lead", workspace: c.directory.path, manager: true)
        var goal = Goal(managerID: lead.id, title: "Travel")
        goal.originManagerID = first.id
        worker.parentID = second; sub.parentID = second
        lead.parentID = first.id; lead.coordinatorGoalID = goal.id
        c.state.sessions += [worker, sub, lead]; c.state.goals = [goal]
        for sender in [worker, sub, lead] {
            _ = try await c.deliverMessage(from: sender.id, to: second, text: sender.title)
        }
        XCTAssertEqual(c.view.managerInboxMessages(for: second).map(\.sourceID), [worker.id, sub.id, lead.id])
        XCTAssertEqual(c.view.managerInboxCount, 0)
        _ = try c.sendMessage(from: worker.id, to: first.id, text: "Addressed to the first")
        XCTAssertEqual(c.view.managerInboxMessages.map(\.detail), ["Addressed to the first"])
    }

    @MainActor func testOwnerAccessMailHandoverAndDefaultChange() async throws {
        let c = try workspace(), first = try XCTUnwrap(c.topManager)
        let second = try c.newManagerConversation()
        c.state.sessions[1].threadID = "second"
        c.recordDiscussionUserMessage(second, text: "Hotel")
        let third = try c.newManagerConversation()
        var lead = Session(projectID: "meta", title: "Lead", workspace: c.directory.path, manager: true)
        var goal = Goal(managerID: lead.id, title: "Compare hotel rooms")
        goal.originManagerID = second
        lead.coordinatorGoalID = goal.id; lead.parentID = second
        c.state.sessions.append(lead); c.state.goals = [goal]
        c.noteManagerActivity(second, goalID: goal.id)
        for id in [first.id, second, third] {
            XCTAssertEqual(c.visibleGoals(for: id).map(\.id), [goal.id])
        }
        XCTAssertTrue(c.otherManagerContext(first)?.contains(goal.title) == true)
        c.managerComposerHasDraft = { $0 == second }
        XCTAssertNil(c.managerMailHold(first, now: Date()))
        XCTAssertNotNil(c.managerMailHold(try XCTUnwrap(c.view.goalManager(second)), now: Date()))
        _ = try c.sendMessage(from: lead.id, to: second, text: "Request")
        XCTAssertEqual(c.view.managerInboxCount, 0)
        XCTAssertEqual(c.view.managerInboxMessages(for: second).map(\.detail), ["Request"])
        try await c.closeManagerConversation(second)
        XCTAssertEqual(c.view.session(lead.id)?.parentID, first.id)
        XCTAssertEqual(c.view.goal(goal.id)?.originManagerID, first.id)
        XCTAssertEqual(c.view.managerInboxMessages.map(\.detail), ["Request"])
        try await c.closeManagerConversation(first.id)
        XCTAssertEqual(c.view.topManager?.id, third)
        XCTAssertEqual(c.view.session(lead.id)?.parentID, third)
        XCTAssertEqual(c.view.goal(goal.id)?.originManagerID, third)
        XCTAssertEqual(c.view.managerInboxMessages.map(\.detail), ["Request"])
        _ = try c.sendMessage(from: lead.id, to: second, text: "Stale target")
        XCTAssertEqual(c.view.managerInboxCount, 2)
        let past = try await c.pastSessions(.goalManager)
        XCTAssertEqual(Set(past.map(\.title)), ["Kyoto", "Hotel"])
    }

    @MainActor func testLegacyUnarchivedRootDoesNotBecomeAnotherConversation() throws {
        let c = try workspace(), replacement = try XCTUnwrap(c.topManager)
        var old = Session(projectID: "meta", title: "Original", workspace: c.directory.path, manager: true)
        old.threadID = "old"
        var report = Session(projectID: "meta", title: "Old report", workspace: c.directory.path)
        report.parentID = old.id
        // Old was archived while Replacement and its discussion were created.
        c.state.sessions.insert(old, at: 0)
        c.state.sessions.append(report)
        func relaunch(_ snapshot: Snapshot) throws -> Coordinator {
            let copy = c.directory.appendingPathComponent(UUID().uuidString)
            try Store(url: copy.appendingPathComponent("ymux.sqlite")).save(snapshot)
            return try Coordinator(directory: copy)
        }
        let upgraded = try relaunch(c.state)
        XCTAssertEqual(upgraded.view.goalManagers.map(\.id), [replacement.id])
        XCTAssertEqual(upgraded.managerDiscussion.map(\.body), ["Kyoto"])
        XCTAssertEqual(upgraded.view.session(old.id)?.parentID, replacement.id)
        XCTAssertEqual(upgraded.view.session(old.id)?.threadID, "old")
        XCTAssertEqual(upgraded.view.session(report.id)?.parentID, old.id)
        let second = try upgraded.newManagerConversation()
        let reopened = try relaunch(upgraded.state)
        XCTAssertEqual(reopened.view.goalManagers.map(\.id), [replacement.id, second])
        XCTAssertEqual(reopened.managerDiscussion.map(\.body), ["Kyoto"])

        var noDiscussion = c.state
        noDiscussion.managerDiscussion = nil
        noDiscussion.reconcileLegacyManagerRoots()
        XCTAssertEqual(noDiscussion.sessions.filter(\.isGoalManager).map(\.id), [old.id])
    }

    /// #508: every goal manager conversation gets the goal manager's text, and an extra root from an
    /// older version, which the upgrade puts under the goal manager, a subordinate manager's.
    @MainActor func testEachConversationGetsTheGoalManagersInstructionsAndAMigratedRootASubordinates() throws {
        let c = try workspace(), first = try XCTUnwrap(c.topManager)
        var extra = Session(projectID: "meta", title: "Extra root", workspace: c.directory.path, manager: true)
        extra.threadID = "extra"
        c.state.sessions.append(extra)
        c.state.reconcileLegacyManagerRoots()
        let second = try c.newManagerConversation()
        try c.setGoalRoutingInstructions("Use the notes project.")
        XCTAssertEqual(c.view.goalManagers.map(\.id), [first.id, second])
        for id in [first.id, second] {
            let text = c.currentInstructions(try XCTUnwrap(c.view.session(id)))
            XCTAssertTrue(text.hasPrefix("You are the on-demand goal manager."), text)
            XCTAssertTrue(text.contains("Use the notes project."))
        }
        let text = c.currentInstructions(try XCTUnwrap(c.view.session(extra.id)))
        XCTAssertTrue(text.hasPrefix("You are a subordinate ymux manager."), text)
        XCTAssertTrue(text.contains("Your reporting manager ID is \(first.id)."))
        XCTAssertFalse(text.contains("Use the notes project."))
    }

    @MainActor func testAdoptionLeavesManagersAndExistingParentLinksAlone() throws {
        let c = try workspace(), first = try XCTUnwrap(c.topManager)
        var former = Session(projectID: "meta", title: "Archived", workspace: c.directory.path, manager: true)
        former.archived = true
        var lead = Session(projectID: "meta", title: "Goal lead", workspace: c.directory.path, manager: true)
        lead.coordinatorGoalID = "goal"
        var sub = Session(projectID: "meta", title: "Sub-manager", workspace: c.directory.path, manager: true)
        sub.parentID = former.id
        var worker = Session(projectID: "meta", title: "Worker", workspace: c.directory.path)
        worker.parentID = former.id
        let orphan = Session(projectID: "meta", title: "Orphan", workspace: c.directory.path)
        c.state.sessions += [former, lead, sub, worker, orphan]
        c.adoptUnassignedSessions()
        XCTAssertNil(c.view.session(lead.id)?.parentID)
        XCTAssertEqual(c.view.session(sub.id)?.parentID, former.id)
        XCTAssertEqual(c.view.session(worker.id)?.parentID, former.id)
        XCTAssertEqual(c.view.session(orphan.id)?.parentID, first.id)
    }

    @MainActor func testSingleManagerUpgradeAndCreationOrderAfterReopeningTheStore() throws {
        let c = try workspace(), first = try XCTUnwrap(c.topManager)
        let database = c.directory.appendingPathComponent("relaunch.sqlite")
        let original = try XCTUnwrap(c.state.managerDiscussion)
        var legacy = c.state
        legacy.managerDiscussion?.name = nil
        XCTAssertNil(legacy.additionalManagerDiscussions)
        XCTAssertNil(first.managerLastUsedAt)
        try Store(url: database).save(legacy)
        c.state = try Store(url: database).load()
        XCTAssertEqual(c.view.goalManagers.map(\.id), [first.id])
        XCTAssertEqual(c.view.managerDiscussion, original.entries)
        XCTAssertEqual(c.view.managerDescription(first.id), "Kyoto")

        let second = try c.newManagerConversation()
        c.state.sessions[1].threadID = "hotel"
        c.recordDiscussionUserMessage(second, text: "Compare hotels")
        let third = try c.newManagerConversation()
        try c.renameManagerConversation(second, name: "Hotels")
        c.useManagerConversation(second)
        try Store(url: database).save(c.state)
        c.state = try Store(url: database).load()
        XCTAssertEqual(c.view.goalManagers.map(\.id), [first.id, second, third])
        XCTAssertEqual(c.view.recentManager?.id, second)
        XCTAssertEqual(c.view.managerDiscussion, original.entries)
        XCTAssertEqual(c.view.managerDescription(second), "Hotels")
        XCTAssertEqual(c.view.discussionForManager(second)?.entries.map(\.body), ["Compare hotels"])
        XCTAssertEqual(try c.newManagerConversation(), third)
        XCTAssertEqual(c.hibernationFacts(c.state.sessions[1]).role, .manager)
        XCTAssertNotEqual(c.hibernationFacts(c.state.sessions[0]).role, .manager)
    }

    @MainActor func testWorkingConversationIsInterruptedAndSavedBeforeItCloses() async throws {
        let c = try workspace(), first = try XCTUnwrap(c.topManager)
        let second = try c.newManagerConversation()
        c.state.sessions[1].threadID = "other"
        c.state.sessions[1].activity = "Idle"
        try await c.connectFixtureCodex(delay: 30) { _ in "Should have been interrupted" }
        defer { c.client.disconnect() }
        try await c.messageGoalManager("Review trains", conversationID: second)
        XCTAssertNotNil(c.view.goalManager(second)?.activeTurn)
        try await c.closeManagerConversation(second)
        XCTAssertEqual(c.view.goalManagers.map(\.id), [first.id])
        XCTAssertNil(c.view.session(second)?.activeTurn)
        let past = try await c.pastSessions(.goalManager)
        XCTAssertEqual(past.map(\.title), ["Review trains"])
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Kyoto"])
    }

    @MainActor func testTargetedClearAndQuickChatHandoffFollowSeparateSelections() async throws {
        let c = try workspace(), first = try XCTUnwrap(c.topManager)
        let second = try c.newManagerConversation()
        c.state.sessions[1].threadID = "other"
        c.state.sessions[1].activity = "Idle"
        c.recordDiscussionUserMessage(second, text: "Check reservations")
        let server = try WebSocketFixture(threadLifecycle: true)
        defer { c.client.disconnect(); withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        let cleared = try await c.clearGoalManager(requestID: "second-clear", conversationID: second)
        XCTAssertTrue(cleared)
        XCTAssertEqual(c.view.discussionForManager(second)?.entries, [])
        XCTAssertEqual(c.view.discussionForManager(second)?.clears, 1)
        XCTAssertEqual(c.view.managerDiscussionClears, 0)
        XCTAssertEqual(c.view.goalManagers.map(\.id), [first.id, second])
        XCTAssertEqual(try c.newManagerConversation(), second)
        let past = try await c.pastSessions(.goalManager)
        XCTAssertEqual(past.map(\.title), ["Check reservations"])
        var chat = Session(projectID: "meta", title: "Quick chat", workspace: c.directory.path)
        chat.quickChat = true; chat.standalone = true; chat.threadID = "quick"; chat.activity = "Idle"
        c.state.sessions.append(chat)
        let response = try await c.handOffQuickChat(chat.id, title: "Flights", summary: "Check flights")
        XCTAssertEqual(response["manager_id"] as? String, second)
        XCTAssertEqual(c.view.discussionForManager(second)?.entries.map(\.body), ["Check flights"])
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Kyoto"])
    }

    @MainActor func testLegacyAndTargetedMessaging() async throws {
        let c = try workspace(), first = try XCTUnwrap(c.topManager)
        let server = try WebSocketFixture()
        defer { c.client.disconnect(); withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        let second = try c.newManagerConversation()
        c.state.sessions[1].threadID = "second"
        let targeted = await c.handleControlRequest(["command": "message-manager", "text": "Private", "conversationID": second])
        XCTAssertEqual(targeted["ok"] as? Bool, true)
        let legacy = await c.handleControlRequest(["command": "message-manager", "text": "Default"])
        XCTAssertEqual(legacy["ok"] as? Bool, true)
        let stale = await c.handleControlRequest(["command": "message-manager", "text": "Never", "conversationID": "closed"])
        XCTAssertEqual(stale["ok"] as? Bool, false)
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Kyoto", "Default"])
        XCTAssertEqual(c.view.discussionForManager(second)?.entries.map(\.body), ["Private"])
        XCTAssertEqual(c.topManager?.id, first.id)
    }
}
