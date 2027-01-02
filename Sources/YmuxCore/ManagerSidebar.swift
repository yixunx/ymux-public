import Foundation

extension Coordinator {
    func sidebarAction(_ name: String, _ args: Object) throws -> Object {
        let groupID = string(args["group_id"])
        switch name {
        case "list_goal_groups":
            return ["groups": goalGroups.map { group -> Object in
                let members = group.goals.map { key -> Object in
                    var member: Object = ["goal_id": SidebarOrder.goalID(key)]
                    member["host_id"] = SidebarOrder.host(key)
                    return member
                }
                var row: Object = ["group_id": group.id, "name": group.name, "members": members]
                row["expanded"] = macAppearance?.groupExpanded(group.id)
                return row
            }]
        case "create_goal_group":
            let created = try createGoalGroup(named: string(args["name"]))
            return ["group_id": created.id, "name": created.name]
        case "rename_goal_group":
            try renameGoalGroup(groupID, to: string(args["name"]))
        case "delete_goal_group":
            guard goalGroups.contains(where: { $0.id == groupID }) else { throw YmuxError.message("Unknown group") }
            deleteGoalGroup(groupID)
        case "move_goal_group":
            let target = string(args["relative_to"])
            guard groupID != target, goalGroups.contains(where: { $0.id == groupID }), goalGroups.contains(where: { $0.id == target }) else {
                throw YmuxError.message("Choose two different groups")
            }
            moveGoalGroup(groupID, relativeTo: target, after: args["after"] as? Bool == true)
        case "set_goal_group_expanded":
            guard let macAppearance else { throw YmuxError.message("Group expansion requires the Mac app") }
            guard goalGroups.contains(where: { $0.id == groupID }) else { throw YmuxError.message("Unknown group") }
            _ = macAppearance.groupExpanded(groupID, set: args["expanded"] as? Bool)
        case "set_goal_group":
            let id = string(args["goal_id"]), hostID = args["host_id"] as? String
            if let hostID {
                let host = try connectedHost(hostID)
                guard host.view.goal(id) != nil, state.settings.remoteHosts?.contains(where: { $0.id == hostID }) == true else {
                    throw YmuxError.message("Choose a goal on a configured remote host")
                }
            } else if view.goal(id) == nil { throw YmuxError.message("Unknown goal") }
            let key = SidebarOrder.key(host: hostID, goal: id)
            try setGoalGroup(key, to: args["group_id"] as? String)
            var result: Object = ["status": "updated", "goal_id": id]
            result["host_id"] = hostID
            result["group_id"] = goalGroupID(ofKey: key)
            result["shown_group_id"] = shownGoalGroupID(ofKey: key)
            return result
        default: throw YmuxError.message("Unknown sidebar action")
        }
        return ["status": "updated", "group_id": groupID]
    }
}
