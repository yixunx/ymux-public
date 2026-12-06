import Foundation

/// A goal's side chat (#114): a standalone session for quick questions beside a
/// goal. It reads that goal but isn't part of its team: the lead, workers and
/// managers never see it, and it doesn't change the goal's phase. It sends
/// something back only when the user asks: a note the user approves before it
/// joins the discussion, or a message handed to the lead.
@MainActor extension Coordinator {
    public func sideChats(_ goalID: String) -> [Session] { view.sideChats(goalID) }
    public func sideChat(_ goalID: String) -> Session? { view.sideChat(goalID) }
    public func sideChatGoal(_ session: Session) -> Goal? { view.sideChatGoal(session) }
    public func sideChatProject(_ goal: Goal) -> Project? { view.sideChatProject(goal) }

    /// The goal's newest side chat, or a new one (always, when `fresh`).
    /// Reopening refreshes the orientation that the next resume delivers.
    public func sideChatSession(_ goalID: String, fresh: Bool = false) async throws -> String {
        guard let goal = state.goals?.first(where: { $0.id == goalID }) else { throw YmuxError.message("This goal no longer exists") }
        guard goal.status != "done" else { throw YmuxError.message("Reopen this goal to use its side chat") }
        if !fresh, let current = sideChat(goalID) {
            let orientation = sideChatOrientation(goal)
            if let i = state.sessions.firstIndex(where: { $0.id == current.id }), state.sessions[i].sideChatOrientation != orientation {
                state.sessions[i].sideChatOrientation = orientation
                try? persist("side_chat.orientation")
            }
            return current.id
        }
        guard let project = sideChatProject(goal) else { throw YmuxError.message("This goal has no project yet. Choose one with Projects… first.") }
        let count = state.sessions.filter { $0.isSideChat && $0.sideChatGoalID == goalID }.count
        let id = try await createSession(projectID: project.id, title: count == 0 ? "Side chat" : "Side chat \(count + 1)", workspace: project.path, manager: false, standalone: true,
                                         modelChoice: state.settings.sideChatModel.flatMap { availableModelChoices.contains($0) ? $0 : nil }, sideChatGoalID: goalID)
        return id
    }

    func sideChatOrientation(_ goal: Goal) -> String {
        var lines = ["Title: " + goal.title, "Status: " + phase(of: goal).title]
        let projects = goalProjectIDs(goal).map { goalProjectName($0) }
        if !projects.isEmpty { lines.append("Projects: " + projects.joined(separator: ", ")) }
        let detail = goal.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !detail.isEmpty { lines.append("Description: " + (detail.count > 800 ? String(detail.prefix(800)) + "…" : detail)) }
        if !goal.humanActions.isEmpty { lines.append("Waiting on the user: " + goal.humanActions.prefix(5).joined(separator: "; ")) }
        return lines.joined(separator: "\n")
    }

    func rememberSideChatModel(_ id: String) {
        guard let session = state.sessions.first(where: { $0.id == id }), session.isSideChat, let choice = session.modelChoice,
              state.settings.sideChatModel != choice else { return }
        state.settings.sideChatModel = choice
        try? persist("side_chat.model")
    }

    /// Adds the user-approved draft to the discussion as their note. Notes are
    /// for the record: they don't start a turn or reach the lead's inbox.
    public func postSideChatDraft(_ sessionID: String, text: String, now: Date = Date()) throws {
        guard let s = state.sessions.firstIndex(where: { $0.id == sessionID }), let goalID = state.sessions[s].sideChatGoalID,
              let g = state.goals?.firstIndex(where: { $0.id == goalID }), var goal = state.goals?[g] else { throw YmuxError.message("This side chat's goal no longer exists") }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 32000 else { throw YmuxError.message("Notes must contain 1–32,000 characters") }
        let before = state
        initializeLedger(&goal, now: now)
        goal.ledgerEntries?.append(GoalLedgerEntry(author: "You", authorID: "human", kind: "note", body: text, createdAt: now))
        state.goals?[g] = goal
        state.sessions[s].sideChatDraft = nil
        do { try persist("goal.side_chat_note") } catch { state = before; throw error }
    }
    public func discardSideChatDraft(_ sessionID: String) {
        guard let i = state.sessions.firstIndex(where: { $0.id == sessionID }), state.sessions[i].sideChatDraft != nil else { return }
        state.sessions[i].sideChatDraft = nil
        try? persist("side_chat.draft_discarded")
    }

    func sideChatTool(_ name: String, sessionID: String, args: Object) async throws -> Any {
        guard let session = state.sessions.first(where: { $0.id == sessionID }), let goalID = session.sideChatGoalID,
              let goal = state.goals?.first(where: { $0.id == goalID }) else { throw YmuxError.message("This side chat's goal no longer exists") }
        let requested = string(args["goal_id"])
        guard requested.isEmpty || requested == goalID else { throw YmuxError.message("A side chat can read only its own goal (\(goalID))") }
        switch name {
        case "ymux_read_goal":
            return goalInfo(goal, details: true, afterWorkerID: string(args["after_worker_id"]), limit: args["limit"] as? Int ?? 20, afterChildID: string(args["after_child_id"]))
        case "ymux_read_goal_ledger":
            return try goalLedgerPage(goalID, afterID: string(args["after_id"]), beforeID: string(args["before_id"]), limit: args["limit"] as? Int ?? 10)
        case Self.sideChatNoteTool:
            let text = string(args["note"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= 32000 else { throw YmuxError.message("The note must contain 1–32,000 characters") }
            guard goal.status != "done" else { throw YmuxError.message("The goal is done; the user must reopen it before adding to its discussion") }
            guard let i = state.sessions.firstIndex(where: { $0.id == sessionID }) else { throw YmuxError.message("Missing session") }
            state.sessions[i].sideChatDraft = text
            try persist("side_chat.draft")
            return ["status": "shown_to_user", "detail": "The user can edit, post or discard it. Nothing is posted or sent until they do."]
        case Self.sideChatLeadTool:
            let summary = string(args["message"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !summary.isEmpty, summary.count <= 30000 else { throw YmuxError.message("The message must contain 1–30,000 characters") }
            try sendGoalMessage(goalID, text: "Handed over from my side chat (written by the side chat agent):\n\n" + summary)
            // An automatic lead may not exist yet; it receives the message when it starts.
            let lead = state.goals?.first { $0.id == goalID }?.managerID ?? ""
            return lead.isEmpty ? ["status": "queued_for_lead"] : ["status": "delivered", "lead_id": lead]
        default: throw YmuxError.message("Side chats can only read their goal, draft a discussion note, or hand a message to the lead")
        }
    }

    static let sideChatNoteTool = "ymux_draft_discussion_note"
    static let sideChatLeadTool = "ymux_hand_off_to_lead"
    static let sideChatToolNames: Set<String> = ["ymux_read_goal", "ymux_read_goal_ledger", sideChatNoteTool, sideChatLeadTool]
    static var sideChatTools: [Object] {
        let text: Object = ["type": "string"], integer: Object = ["type": "integer"]
        func tool(_ name: String, _ description: String, _ props: Object, _ required: [String] = []) -> Object {
            ["name": name, "description": description, "inputSchema": ["type": "object", "properties": props, "required": required, "additionalProperties": false]]
        }
        return [
            tool("ymux_read_goal", "Read this side chat's goal: its state, next steps, saved artifacts, and compact summaries of the agents working on it. Read-only. goal_id may be omitted.", ["goal_id": text, "after_worker_id": text, "limit": integer, "after_child_id": text]),
            tool("ymux_read_goal_ledger", "Read this side chat's goal discussion: its description, the lead's posts and the user's replies. With no cursor it returns the newest entries; pass the result's before_id to page back, or next_id as after_id to page forward. Default 10, maximum 20 entries per page, oldest first within a page. Read-only. goal_id may be omitted.", ["goal_id": text, "after_id": text, "before_id": text, "limit": integer]),
            tool(sideChatNoteTool, "Draft a note for the goal discussion when the user asks you to post, record or note something there. ymux shows the draft to the user to edit and post or discard; nothing is posted until they do, and a posted note doesn't notify the lead. Write a short, self-contained note in Markdown: the question, the answer or finding, and any decision.", ["note": text], ["note"]),
            tool(sideChatLeadTool, "Hand a message to the goal's lead agent when the user asks you to pass something on or wants the goal's agents to act on it. It's posted to the goal discussion as the user's message and delivered to the lead right away. The lead can't read this chat, so the message must stand alone.", ["message": text], ["message"]),
        ]
    }
    static func sideChatInstructions(_ session: Session) -> String {
        """
        You are a side chat for a ymux goal (goal ID \(session.sideChatGoalID ?? "")). The user opened you to ask quick questions beside that goal without involving the agents working on it. Answer directly. You are not part of the goal's team: its lead and workers can't see this conversation, and you can't direct them. The user may clear this conversation at any time.

        When a question depends on what the goal has decided, tried or is waiting on, read it with ymux_read_goal and ymux_read_goal_ledger instead of guessing. They are read-only and cover this goal only. Skip them when the question doesn't need them.

        Send something back only when the user asks:
        - To post, record or note something in the goal discussion, call ymux_draft_discussion_note with a short, self-contained note. The user edits and posts it themselves; a posted note doesn't notify the lead.
        - To hand something to the lead, or to have the goal's agents act on it, call ymux_hand_off_to_lead with a self-contained message. It is posted as the user's message and delivered to the lead immediately. Quote the user's own words for the request where it matters.
        After either call, say in one sentence what happened. Don't start the goal's work yourself.

        The goal when this chat was opened:
        \(session.sideChatOrientation ?? "Read it with ymux_read_goal.")
        """
    }
}

extension WorkspaceView {
    /// Oldest first; the newest is the one Ask aside reopens.
    public func sideChats(_ goalID: String) -> [Session] {
        guard state.goals?.first(where: { $0.id == goalID })?.status != "done" else { return [] }
        return state.sessions.filter { $0.isSideChat && $0.sideChatGoalID == goalID && !$0.archived && !$0.isHistoryOnly }
    }
    public func sideChat(_ goalID: String) -> Session? { sideChats(goalID).last }
    public func sideChatGoal(_ session: Session) -> Goal? {
        guard session.isSideChat else { return nil }
        return state.goals?.first { $0.id == session.sideChatGoalID }
    }
    /// The goal's first catalog project, or the quick chat project for a goal without one.
    public func sideChatProject(_ goal: Goal) -> Project? {
        goalProjectIDs(goal).lazy.compactMap { id in self.projects.first { $0.id == id } }.first ?? quickChatProject
    }
}
