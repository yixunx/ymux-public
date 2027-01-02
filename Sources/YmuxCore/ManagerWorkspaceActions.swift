import Foundation
import YmuxProtocol

extension Coordinator {
    func projectAction(_ name: String, _ args: Object) throws -> Object {
        let id = string(args["project_id"])
        switch name {
        case "list_project_settings":
            let settings = state.settings
            var result: Object = ["tidy_up_candidates": view.tidyUpCandidates().map(\.project.id)]
            if !settings.metaProject.isEmpty { result["manager_home"] = settings.metaProject }
            result["quick_chat_project"] = settings.quickChatProjectID
            return result
        case "set_manager_home":
            guard args["clear"] as? Bool == true || projects.contains(where: { $0.id == id }) else {
                throw YmuxError.message("Choose a catalog project from ymux_list_projects")
            }
            state.settings.metaProject = id
        case "reset_project_icon":
            try setProjectIcon(id, iconID: nil)
        default: throw YmuxError.message("Unknown project action")
        }
        return ["status": "updated", "applied": args]
    }

    func conversationAction(_ name: String, _ args: Object) async throws -> Object {
        switch name {
        case "list_conversations":
            let sessions = view.goalManagers + view.quickChats
            return ["conversations": sessions.map { session -> Object in
                let kind: SessionDiscussionKind = session.isGoalManager ? .goalManager : .quickChat
                let name = session.isGoalManager ? view.managerDescription(session.id) : view.quickChatDescription(session.id)
                return ["session_id": session.id, "kind": kind.rawValue, "name": name, "project_id": session.projectID]
            }]
        case "new_manager_conversation":
            return ["session_id": try newManagerConversation()]
        case "new_quick_chat":
            return ["session_id": try await newQuickChatConversation(projectID: args["project_id"] as? String)]
        case "rename_conversation":
            let id = string(args["session_id"]), title = string(args["name"])
            if view.goalManager(id) != nil { try renameManagerConversation(id, name: title) }
            else { try await renameQuickChatConversation(id, name: title) }
            return ["session_id": id, "status": "renamed"]
        case "list_past_sessions":
            guard let kind = SessionDiscussionKind(rawValue: string(args["kind"])) else { throw YmuxError.message("Choose a conversation kind") }
            let query = string(args["query"])
            var saved = try await pastSessions(kind).filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }[...]
            if let after = args["after_id"] as? String {
                guard let index = saved.firstIndex(where: { $0.id == after }) else { throw YmuxError.message("Unknown past session cursor") }
                saved = saved[(index + 1)...]
            }
            let page = saved.prefix(30), iso = HostISO8601()
            let rows: [Object] = page.map {
                ["id": $0.id, "title": $0.title, "project": $0.projectName, "provider": $0.provider.rawValue,
                 "last_used_at": iso.string(from: $0.lastUsedAt), "messages": $0.messages]
            }
            var result: Object = ["sessions": rows]
            if saved.count > page.count { result["next_id"] = page.last?.id }
            return result
        default: throw YmuxError.message("Unknown conversation action")
        }
    }

    func managerReviewAction(_ name: String, _ args: Object) throws -> Object {
        if name == "reorder_reviews" {
            guard let ids = args["guide_ids"] as? [String], let expected = args["expected_order"] as? [String] else {
                throw YmuxError.message("Choose review IDs")
            }
            let changed = try setReviewGuideOrder(goalID: string(args["goal_id"]), guideIDs: ids, expectedOrder: expected)
            return ["changed": changed, "guide_ids": ids]
        }
        let id = string(args["guide_id"])
        guard reviewGuide(id) != nil else { throw YmuxError.message("Unknown review") }
        if let hidden = args["hidden"] as? Bool { try setReviewGuideHidden(id, hidden) }
        else if let done = args["done"] as? Bool { try setReviewGuideRemoved(id, done) }
        else if args["mark_read"] as? Bool == true { markReviewGuideSeen(id) }
        else { try renameReviewGuide(id, to: args["name"] as? String) }
        return ["guide_id": id, "status": "updated"]
    }
}
