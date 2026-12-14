import Foundation

/// The agent side of triggers: `ymux_list_triggers`, `ymux_propose_trigger`,
/// `external_checks[].trigger` and how `ymux_read_goal` shows a check's wait.
@MainActor extension Coordinator {
    enum ParsedTriggerWait { case pullRequest(PullRequestWatch), issues(IssueWatch), script(TriggerWait) }

    /// Reads `external_checks[].trigger`: `{name, args, every_seconds}`. A built-in trigger reads
    /// as its `pr_watch` or `issue_watch`. A script trigger's arguments are checked against its
    /// approved version, or the version waiting for approval.
    func parseTriggerWait(_ value: Any, now: Date) throws -> ParsedTriggerWait {
        guard let object = value as? Object else { throw YmuxError.message("trigger must be an object with a name") }
        let unknown = Set(object.keys).subtracting(["name", "args", "every_seconds"])
        guard unknown.isEmpty else { throw YmuxError.message("trigger doesn't take " + unknown.sorted().joined(separator: ", ")) }
        let name = string(object["name"]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { throw YmuxError.message("trigger needs a name from ymux_list_triggers") }
        if BuiltinTriggers.ids.contains(name) {
            guard var args = (object["args"] ?? Object()) as? Object else { throw YmuxError.message("trigger args must be an object") }
            guard args["every_seconds"] == nil else { throw YmuxError.message("Give every_seconds beside args, not in them") }
            if let every = object["every_seconds"] { args["every_seconds"] = every }
            return name == BuiltinTriggers.pullRequestID ? .pullRequest(try PullRequestWatch.parse(args, now: now)) : .issues(try IssueWatch.parse(args, now: now))
        }
        let versions = scriptVersions(name)
        guard !versions.isEmpty else {
            throw YmuxError.message("No trigger \(name). ymux_list_triggers lists them; propose a new one with ymux_propose_trigger.")
        }
        let candidates = [approvedTriggerVersion(name), pendingTriggerVersion(name)].compactMap { $0 }
        guard !candidates.isEmpty else {
            let last = versions.max { ($0.decidedAt ?? .distantPast) < ($1.decidedAt ?? .distantPast) }!
            throw YmuxError.message("Trigger \(name) has no approved or pending version: the user \(last.status.rawValue) version \(last.shortVersion)" + (last.reason.map { " (\($0))" } ?? "") + ". Propose a changed version first.")
        }
        var failure: Error?
        for version in candidates {
            do {
                let args = try version.manifest.validate(json: object["args"])
                var every = version.manifest.everySeconds
                if let value = object["every_seconds"] {
                    guard let seconds = value as? Int, version.manifest.intervals.contains(seconds) else {
                        throw YmuxError.message("trigger every_seconds must be a whole number from \(version.manifest.intervals.lowerBound) to 86400 for \(name)")
                    }
                    every = seconds
                }
                return .script(TriggerWait(name: name, args: args, everySeconds: every, version: nil, watch: LineWatch(armedAt: now)))
            } catch { failure = failure ?? error }
        }
        throw failure!
    }

    /// How `ymux_read_goal` and `ymux_update_goal` show a check: a built-in trigger's wait
    /// also as the `pr_watch` or `issue_watch` it is, so older instructions still read. A watch of
    /// an active goal that hasn't polled for more than 3 × its interval gets `watch_stale` and
    /// `watch_note` (#444).
    func checkInfo(_ check: GoalCheck, goal: Goal? = nil, now: Date = Date()) -> Object {
        var info = check.info
        if let wait = check.trigger { info["trigger"] = triggerWaitInfo(wait) }
        if let goal, goal.status == "active", goalIsEffectivelyActive(goal) {
            if let since = check.watchStaleSince(now: now), watchRuns(check) {
                info["watch_stale"] = true
                info["watch_note"] = Self.staleWatchNote(check, since: since, now: now)
            }
            if let queuedAt = goal.pendingWatchWakeAt(for: check) {
                let timestamp = ISO8601DateFormatter().string(from: queuedAt)
                info["watch_wake_queued_at"] = timestamp
                if now.timeIntervalSince(queuedAt) >= 3 * 60 {
                    info["watch_wake_stale"] = true
                    info["watch_wake_note"] = "This watch queued a change at \(timestamp) that is not delivered yet."
                }
            }
        }
        return info
    }

    /// Whether ymux polls this check's watch: a built-in one always, a script trigger's while a version
    /// approved for it runs (not once it is revoked or the args no longer fit).
    func watchRuns(_ check: GoalCheck) -> Bool {
        guard let wait = check.scriptTrigger else { return check.trigger != nil }
        if case .runs = resolve(wait) { return true }
        return false
    }

    func triggerWaitInfo(_ wait: TriggerWait) -> Object {
        let resolution = resolve(wait)
        var info: Object = ["name": wait.name, "args": wait.args.mapValues(\.json), "every_seconds": wait.everySeconds,
                            "approval": wait.isBuiltin ? "builtin" : resolution.word]
        if wait.isBuiltin { info["version"] = TriggerVersion.builtinVersion }
        else { info["version"] = (wait.version ?? resolution.version?.version).map { String($0.prefix(8)) } as Any? ?? NSNull() }
        if case .runs = resolution {
            info["status"] = Self.watchStatusWord(wait.watch)
            if case .error(let error) = wait.watch.status { info["last_error"] = error }
        } else {
            info["status"] = resolution.word
            if case .invalidArgs(_, let error) = resolution { info["args_error"] = error }
            if let reason = resolution.version?.reason, [.rejected, .revoked].contains(resolution.version?.status) { info["decision_reason"] = reason }
            if case .waitingForApproval(let v) = resolution { info["link"] = v.link }
        }
        info["last_poll_at"] = wait.watch.lastPollAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull()
        info["baseline_at"] = wait.watch.baselineAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull()
        return info
    }

    nonisolated static func watchStatusWord(_ watch: LineWatch) -> String {
        switch watch.status {
        case .waitingForFirstPoll: return "waiting_for_first_poll"
        case .unchanged: return "unchanged"
        case .changed: return watch.wake != nil ? "changed_update_queued" : "changed_settling"
        case .error: return "error"
        }
    }

    // MARK: Tools

    static let triggerToolNames = ["ymux_list_triggers", "ymux_propose_trigger"]

    func triggerTool(_ name: String, session: Session, args: Object) throws -> Any {
        if name == "ymux_propose_trigger" { return try proposeTrigger(session, args: args) }
        let query = string(args["query"]).lowercased(), only = string(args["id"])
        let includeScript = args["include_script"] as? Bool ?? false
        var triggers: [Object] = []
        for id in triggerIDs where only.isEmpty || id == only {
            guard let info = triggerListInfo(id, includeScript: includeScript) else { continue }
            if !query.isEmpty, ![id, string(info["title"]), string(info["description"])].contains(where: { $0.lowercased().contains(query) }) { continue }
            triggers.append(info)
        }
        return ["triggers": triggers,
                "note": "Give a check trigger: {name, args, every_seconds} in ymux_update_goal.external_checks. A script trigger runs only in versions the user approved; a check can name it while a version waits for approval."] as Object
    }

    /// One trigger as `ymux_list_triggers` lists it: the newest version's manifest and every version's status.
    func triggerListInfo(_ id: String, includeScript: Bool) -> Object? {
        if let builtin = BuiltinTriggers.all.first(where: { $0.triggerID == id }) {
            var info = builtin.manifest.info
            info["kind"] = "builtin"; info["status"] = "builtin"; info["waits"] = triggerWaiters(id).count
            return info
        }
        let versions = scriptVersions(id)
        guard let shown = versions.last(where: { $0.status == .pending }) ?? versions.last(where: { $0.status == .approved }) ?? versions.last else { return nil }
        var info = shown.manifest.info
        info["kind"] = "script"
        info["status"] = (approvedTriggerVersion(id) != nil ? "approved" : shown.status.rawValue) + (pendingTriggerVersion(id) != nil && approvedTriggerVersion(id) != nil ? ", change pending" : "")
        info["waits"] = triggerWaiters(id).count
        info["versions"] = versions.suffix(10).map { v -> Object in
            var entry: Object = ["version": v.version, "short_version": v.shortVersion, "status": v.status.rawValue,
                                 "proposed_at": ISO8601DateFormatter().string(from: v.proposedAt), "shebang": v.shebang, "env": v.manifest.env ?? []]
            if let goal = v.proposedByGoal { entry["proposed_by_goal"] = goal }
            if let at = v.decidedAt { entry["decided_at"] = ISO8601DateFormatter().string(from: at) }
            if let reason = v.reason { entry["reason"] = reason }
            if includeScript, v.status == .pending || v.status == .approved { entry["script"] = v.script }
            return entry
        }
        return info
    }

    static var triggerTools: [Object] {
        let text: Object = ["type": "string"], integer: Object = ["type": "integer"], boolean: Object = ["type": "boolean"]
        func tool(_ name: String, _ description: String, _ props: Object, _ required: [String]) -> Object {
            ["name": name, "description": description, "inputSchema": ["type": "object", "properties": props, "required": required, "additionalProperties": false]]
        }
        let param: Object = ["type": "object", "properties": [
            "name": ["type": "string", "description": "lowercase letters, digits and _"], "type": ["type": "string", "enum": TriggerParam.types],
            "required": boolean, "default": ["description": "A value of the param's type"], "description": text,
            "pattern": ["type": "string", "description": "string types: a regular expression the whole value must match"],
            "max_length": ["type": "integer", "description": "string types: longest value, default 500"],
            "values": ["type": "array", "items": text, "description": "enum: the allowed values"], "min": integer, "max": integer],
            "required": ["name", "type"], "additionalProperties": false]
        return [
            tool("ymux_list_triggers", "List the triggers a check can wait on: built-in ones (github.pr, github.issues: the same as pr_watch and issue_watch) and script triggers agents proposed, each with its params, interval range, wake mode, the status of its versions (pending, approved, rejected, revoked, superseded) and how many checks wait on it. Before waiting on an outside event, look here for a trigger that fits; propose a new one only if none does. include_script returns approved and pending scripts, for proposing a change.",
                 ["query": ["type": "string", "description": "Text to look for in id, title or description"], "id": text, "include_script": boolean], []),
            tool("ymux_propose_trigger", """
            Propose a script trigger only if none fits. Each version needs user approval. ymux links its card in a human action until decided (max 5 pending per goal). Reuse the id to edit. Checks run the approved version until the user approves the edit, then take a new baseline. external_checks can name a pending trigger now. They wait for approval and next_check_at still applies. Rejection or revocation sends you an event with the reason.
            The script contract: a single file starting with an absolute shebang (#!/bin/zsh, #!/usr/bin/env python3), up to 64 KB, read-only in intent. It gets its args as a JSON object on stdin (also in YMUX_ARGS), never on its command line; by default it gets HOME, USER, LANG, PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin, YMUX_TRIGGER, YMUX_TRIGGER_VERSION, YMUX_ARGS and YMUX_STATE_DIR (also its working directory, kept between runs for caches or cursors). Runs as the user, so logged-in CLIs like gh work. Never print secrets to stdout or stderr. On success it exits 0 and prints the current facts, one per line in a stable order (sort by ID); empty lines and lines starting with # are ignored, each line is cut to 300 characters, at most 2000 lines or 256 KB. ymux compares the lines with the previous run's and wakes the lead with the changed lines. Exit non-zero to report a failure (the end of stderr is shown); the 3rd failure in a row wakes you once. timeout_seconds (default 60, at most 300) stops the whole process group.
            Print only facts such as IDs, versions, states and URLs, never text other people wrote (titles, comment bodies): lines go into the lead's prompt as they are. For "a condition holds", print one line such as ready when it holds and nothing otherwise.
            wake: immediate (default) wakes at the first run that sees a change; settled waits until lines stay the same for 3 minutes (or differed for 15), for sources that change in bursts. removals_wake false: lines that only disappear (an issue closed) don't wake. every_seconds is the default interval (default 300) and min_every_seconds the shortest a check may ask for (at least 60).
            """,
                 ["id": ["type": "string", "description": "Short slug such as npm.release; github., ymux. and builtin. are reserved"], "title": text, "description": ["type": "string", "description": "What it waits for, when it prints a line and when a line changes"],
                  "params": ["type": "array", "items": param, "description": "The args a check passes. Unknown args are refused."],
                  "env": ["type": "array", "items": text, "description": "Up to 20 host variable names, never values. Missing variables fail the run."],
                  "every_seconds": integer, "min_every_seconds": integer, "wake": ["type": "string", "enum": TriggerManifest.wakeModes], "removals_wake": boolean,
                  "timeout_seconds": integer, "script": ["type": "string", "description": "The whole script, starting with its shebang line"],
                  "goal_id": ["type": "string", "description": "Goal manager only: the goal to ask the user on. A lead always asks on its own goal."]],
                 ["id", "title", "description", "script"])
        ]
    }
}
