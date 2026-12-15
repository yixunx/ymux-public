import Foundation
import YmuxProtocol

/// Where a wait on a trigger stands: which version runs for it, or why none does.
public enum TriggerWaitResolution: Equatable, Sendable {
    /// This approved (or built-in) version runs for the wait.
    case runs(TriggerVersion)
    /// The wait's arguments fit a version the user hasn't approved yet; nothing runs until then.
    case waitingForApproval(TriggerVersion)
    case rejected(TriggerVersion)
    case revoked(TriggerVersion)
    /// The approved version's params don't accept the wait's arguments.
    case invalidArgs(TriggerVersion, String)
    /// No trigger with that name (never proposed, or deleted).
    case unknown

    /// The word the checks panel, `ymux_read_goal` and the host API use.
    public var word: String {
        switch self {
        case .runs: return "approved"
        case .waitingForApproval: return "waiting_for_approval"
        case .rejected: return "rejected"
        case .revoked: return "revoked"
        case .invalidArgs: return "args_invalid"
        case .unknown: return "unknown_trigger"
        }
    }
    public var version: TriggerVersion? {
        switch self {
        case .runs(let v), .waitingForApproval(let v), .rejected(let v), .revoked(let v), .invalidArgs(let v, _): return v
        case .unknown: return nil
        }
    }
}

/// A user's decision on a trigger version: from the Mac's Triggers tab, the iPhone
/// or a remote client (host API `trigger.decide`), always naming the exact version.
public enum TriggerDecision: String, Codable, Sendable { case approve, reject, revoke, delete }

/// Who waits on a trigger: a check of an unfinished goal.
public struct TriggerWaiter: Equatable {
    public let goal: Goal
    public let check: GoalCheck
    public let wait: TriggerWait
}

@MainActor extension Coordinator {
    // MARK: Lookup

    /// Script versions of a trigger that aren't deleted, oldest first.
    public func scriptVersions(_ id: String) -> [TriggerVersion] { triggerVersions.filter { $0.triggerID == id && $0.deleted != true } }
    /// The version that runs: the built-in, or the approved script version.
    public func approvedTriggerVersion(_ id: String) -> TriggerVersion? {
        if let builtin = BuiltinTriggers.all.first(where: { $0.triggerID == id }) { return builtin }
        return scriptVersions(id).last { $0.status == .approved }
    }
    public func pendingTriggerVersion(_ id: String) -> TriggerVersion? { scriptVersions(id).last { $0.status == .pending } }
    public func triggerVersion(id: String, version: String) -> TriggerVersion? {
        BuiltinTriggers.all.first { $0.triggerID == id && $0.version == version } ?? triggerVersions.first { $0.triggerID == id && $0.version == version }
    }
    /// Versions waiting for the user, oldest first: the Triggers tab's badge and first section.
    public var pendingTriggerVersions: [TriggerVersion] { triggerVersions.filter { $0.status == .pending && $0.deleted != true } }
    /// Trigger IDs in the order the Triggers tab lists them: built-ins, then scripts by first proposal.
    public var triggerIDs: [String] {
        var seen = Set<String>()
        return (BuiltinTriggers.ids + triggerVersions.filter { $0.deleted != true }.map(\.triggerID)).filter { seen.insert($0).inserted }
    }

    /// Which version runs for a wait, or why none does.
    public func resolve(_ wait: TriggerWait) -> TriggerWaitResolution {
        tracking.access(.host)  // a body showing it redraws when trigger versions change
        if let builtin = BuiltinTriggers.all.first(where: { $0.triggerID == wait.name }) { return .runs(builtin) }
        let versions = scriptVersions(wait.name)
        guard !versions.isEmpty else { return .unknown }
        let pending = versions.last { $0.status == .pending }
        func fits(_ v: TriggerVersion) -> Bool { (try? v.manifest.validate(wait.args)) != nil }
        if let approved = versions.last(where: { $0.status == .approved }) {
            if fits(approved) { return .runs(approved) }
            if let pending, fits(pending) { return .waitingForApproval(pending) }
            do { _ = try approved.manifest.validate(wait.args) } catch { return .invalidArgs(approved, error.localizedDescription) }
        }
        if let pending, fits(pending) { return .waitingForApproval(pending) }
        let decided = versions.filter { [.rejected, .revoked].contains($0.status) }.max { ($0.decidedAt ?? .distantPast) < ($1.decidedAt ?? .distantPast) }
        if let decided { return decided.status == .rejected ? .rejected(decided) : .revoked(decided) }
        if let pending { return .invalidArgs(pending, Self.argsError(pending, wait.args)) }
        return .unknown
    }
    private static func argsError(_ v: TriggerVersion, _ args: TriggerArgs) -> String {
        do { _ = try v.manifest.validate(args); return "" } catch { return error.localizedDescription }
    }

    /// Checks of unfinished goals that wait on a trigger.
    public func triggerWaiters(_ id: String) -> [TriggerWaiter] {
        (state.goals ?? []).filter { $0.status != "done" }.flatMap { goal in
            goal.checks.compactMap { check in check.trigger.flatMap { $0.name == id ? TriggerWaiter(goal: goal, check: check, wait: $0) : nil } }
        }
    }

    // MARK: Proposals

    /// `ymux_propose_trigger`: saves a version as pending and asks the user on the proposing goal.
    public func proposeTrigger(_ session: Session, args: Object, now: Date = Date()) throws -> Object {
        guard session.manager, !session.isStandalone else { throw YmuxError.message("Only a goal's lead or the goal manager can propose a trigger; give the script to your lead") }
        let goalID: String
        if let own = session.coordinatorGoalID {
            guard string(args["goal_id"]).isEmpty || string(args["goal_id"]) == own else { throw YmuxError.message("Use only your assigned goal_id") }
            goalID = own
        } else {
            goalID = string(args["goal_id"])
            if !goalID.isEmpty { _ = try readableGoal(goalID, managerID: session.id) }
        }
        let unknown = Set(args.keys).subtracting(["id", "title", "description", "params", "env", "every_seconds", "min_every_seconds", "wake", "removals_wake", "timeout_seconds", "script", "goal_id"])
        guard unknown.isEmpty else { throw YmuxError.message("ymux_propose_trigger doesn't take " + unknown.sorted().joined(separator: ", ")) }
        let manifest = try Self.parseManifest(args)
        let script = string(args["script"])
        try Self.validateScript(script)
        let hash = TriggerVersion.hash(manifest, script: script)
        var goal = goalID.isEmpty ? nil : state.goals?.first { $0.id == goalID }
        if let goal { guard goal.status != "done" else { throw YmuxError.message("This goal is done") } }

        if var existing = triggerVersions.first(where: { $0.triggerID == manifest.id && $0.version == hash }) {
            switch existing.status {
            case .pending, .approved:
                if existing.deleted == true { existing.deleted = nil; try saveTriggerVersion(existing) }
                return proposalInfo(existing, goal: goal, note: existing.status == .approved ? "This exact version is already approved; checks can use it now." : "This exact version is already waiting for the user's approval.")
            case .rejected, .revoked:
                throw YmuxError.message("The user \(existing.status.rawValue) this exact version of \(manifest.id)" + (existing.reason.map { ": \($0)" } ?? "") + ". Change the script or its settings before proposing it again.")
            case .superseded: break
            }
        }
        let pendingHere = pendingTriggerVersions.filter { goalID.isEmpty ? $0.proposedBySession == session.id && $0.proposedByGoal == nil : $0.proposedByGoal == goalID }
            .filter { $0.triggerID != manifest.id }
        guard pendingHere.count < TriggerVersion.pendingPerGoal else {
            throw YmuxError.message("This goal already has \(TriggerVersion.pendingPerGoal) trigger proposals waiting for the user: " + pendingHere.map(\.triggerID).joined(separator: ", ") + ". Wait for a decision first.")
        }
        var version = TriggerVersion(manifest: manifest, script: script, version: hash, status: .pending, proposedAt: now,
                                     proposedBySession: session.id, proposedByGoal: goalID.isEmpty ? nil : goalID)
        let edit = approvedTriggerVersion(manifest.id)
        let label = "[\(manifest.id) v\(version.shortVersion)](\(version.link))"
        let action = (edit == nil ? "Approve or reject the proposed trigger " : "Approve or reject the change to trigger ") + label + ": " + String(manifest.title.prefix(120))
        if goal != nil { version.humanAction = action }

        let before = state, beforeVersions = triggerVersions
        var wakes = Set<String>()
        do {
            // A newer proposal replaces one still waiting, so the user can't approve a stale version.
            for var older in pendingTriggerVersions where older.triggerID == manifest.id {
                older.status = .superseded; older.decidedAt = now; older.reason = "Replaced by version \(version.shortVersion) before a decision"
                removeTriggerAction(older, replacingOn: goal?.id, now: now, wakes: &wakes)
                try saveTriggerVersion(older)
            }
            try saveTriggerVersion(version)
            if let id = goal?.id, let i = state.goals?.firstIndex(where: { $0.id == id }) {
                var updated = state.goals![i]; let previous = updated
                initializeLedger(&updated, now: now)
                if !updated.humanActions.contains(action) { updated.humanActions.append(action) }
                recordGoalLedgerUpdate(&updated, previous: previous, message: nil, now: now)
                updated.revision += 1; updated.updatedAt = now
                if updated.unseenUpdateAt == nil, !isGoalViewed(updated.id) { updated.unseenUpdateAt = now }
                state.goals![i] = updated
                goal = updated
            }
            try persist("trigger.proposed")
        } catch {
            state = before
            for v in beforeVersions where triggerVersions.first(where: { $0.id == v.id }) != v { try? saveTriggerVersion(v) }
            throw error
        }
        for id in wakes { scheduleWatchWake(id) }
        return proposalInfo(version, goal: goal, note: goal == nil
            ? "Waiting for the user's approval in Scheduled goals → Triggers. Pass goal_id to also ask on a goal."
            : "Waiting for the user's approval. ymux added the human action above to the goal and removes it when the user decides. Checks can already name this trigger; they wait until it's approved.")
    }

    private func proposalInfo(_ v: TriggerVersion, goal: Goal?, note: String) -> Object {
        var info: Object = ["id": v.triggerID, "version": v.version, "short_version": v.shortVersion, "status": v.status.rawValue, "link": v.link, "note": note]
        if let action = v.humanAction, goal?.humanActions.contains(action) == true { info["human_action"] = action }
        if let goal { info["goal_revision"] = goal.revision }
        if let edit = scriptVersions(v.triggerID).last(where: { $0.status == .approved && $0.version != v.version }) { info["replaces_version"] = edit.shortVersion }
        return info
    }

    static func parseManifest(_ args: Object) throws -> TriggerManifest {
        let id = string(args["id"]).trimmingCharacters(in: .whitespaces)
        guard id.range(of: "^[a-z0-9][a-z0-9._-]{1,63}$", options: .regularExpression) != nil else {
            throw YmuxError.message("id must be 2–64 lowercase letters, digits, dots, dashes or underscores, such as npm.release")
        }
        guard !TriggerVersion.reservedPrefixes.contains(where: id.hasPrefix) else {
            throw YmuxError.message("Trigger ids starting with " + TriggerVersion.reservedPrefixes.joined(separator: ", ") + " are ymux's own; pick another, such as gh-actions.run")
        }
        let title = string(args["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let description = string(args["description"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...120).contains(title.count), !title.contains(where: \.isNewline) else { throw YmuxError.message("title must be one line of 1–120 characters") }
        guard (1...2000).contains(description.count) else { throw YmuxError.message("description must be 1–2000 characters: what it waits for, when it prints a line and when a line changes") }
        guard let rawParams = (args["params"] ?? [Any]()) as? [Any], rawParams.count <= 20 else { throw YmuxError.message("params must be a list of up to 20 parameter objects") }
        let params = try rawParams.map(TriggerParam.parse)
        guard Set(params.map(\.name)).count == params.count else { throw YmuxError.message("params names must be distinct") }
        var manifest = TriggerManifest(id: id, title: title, description: description, params: params)
        if let value = args["env"] {
            guard let names = value as? [String], names.count <= 20, Set(names).count == names.count else {
                throw YmuxError.message("env must be a list of up to 20 distinct host variable names")
            }
            for name in names {
                guard name.range(of: #"\A[A-Za-z_][A-Za-z0-9_]{0,127}\z"#, options: .regularExpression) != nil else {
                    throw YmuxError.message("env needs names only: 1–128 ASCII letters, digits or underscores, starting with a letter or underscore")
                }
                guard !["HOME", "USER", "LANG", "PATH"].contains(name), !name.hasPrefix("YMUX_"), !name.hasPrefix("YMUXD_") else {
                    throw YmuxError.message("env can't request reserved name \(name)")
                }
            }
            if !names.isEmpty { manifest.env = names }
        }
        if let value = args["min_every_seconds"] {
            guard let seconds = value as? Int, TriggerManifest.intervalRange.contains(seconds) else { throw YmuxError.message("min_every_seconds must be a whole number from 60 to 86400") }
            manifest.minEverySeconds = seconds
        }
        if let value = args["every_seconds"] {
            guard let seconds = value as? Int, manifest.intervals.contains(seconds) else { throw YmuxError.message("every_seconds must be a whole number from \(manifest.intervals.lowerBound) to 86400") }
            manifest.everySeconds = seconds
        } else { manifest.everySeconds = max(manifest.everySeconds, manifest.minEverySeconds) }
        if let value = args["wake"] {
            guard let wake = value as? String, TriggerManifest.wakeModes.contains(wake) else { throw YmuxError.message("wake must be settled or immediate") }
            manifest.wake = wake
        }
        if let value = args["removals_wake"] {
            guard let flag = value as? Bool else { throw YmuxError.message("removals_wake must be true or false") }
            manifest.removalsWake = flag
        }
        if let value = args["timeout_seconds"] {
            guard let seconds = value as? Int, TriggerManifest.timeoutRange.contains(seconds) else { throw YmuxError.message("timeout_seconds must be a whole number from 1 to 300") }
            manifest.timeoutSeconds = seconds
        }
        return manifest
    }

    static func validateScript(_ script: String) throws {
        guard !script.isEmpty, script.utf8.count <= TriggerVersion.scriptLimit else { throw YmuxError.message("script must be 1 byte to 64 KB") }
        guard !script.contains("\u{0}") else { throw YmuxError.message("script can't contain NUL bytes") }
        let first = script.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard first.hasPrefix("#!/"), first.count > 3, !first.contains("\r") else {
            throw YmuxError.message("script's first line must be a shebang with an absolute path, such as #!/bin/zsh or #!/usr/bin/env python3")
        }
    }

    // MARK: Decisions

    /// Approve, reject, revoke or delete. `version` must be the version the user looked at:
    /// approving or rejecting needs the pending version, revoking the approved one.
    public func decideTrigger(id: String, version: String, decision: TriggerDecision, reason: String? = nil, now: Date = Date()) throws {
        guard !BuiltinTriggers.ids.contains(id) else { throw YmuxError.message("Built-in triggers can't be approved, revoked or deleted") }
        guard var target = triggerVersions.first(where: { $0.triggerID == id && $0.version == version }), target.deleted != true else {
            throw YmuxError.message("No trigger \(id) version \(version.prefix(8))")
        }
        let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { String($0.prefix(2000)) }
        let before = state, beforeVersions = triggerVersions
        var events: [(goalID: String, text: String)] = []
        var wakes = Set<String>()
        do {
            switch decision {
            case .approve, .reject:
                guard target.status == .pending else {
                    throw YmuxError.message("Version \(target.shortVersion) of \(id) isn't the one waiting for a decision" + (pendingTriggerVersion(id).map { "; version \($0.shortVersion) is" } ?? " (it is \(target.status.rawValue))"))
                }
                target.decidedAt = now
                if decision == .approve {
                    for var old in scriptVersions(id) where old.status == .approved {
                        old.status = .superseded; old.decidedAt = now; old.reason = "Replaced by version \(target.shortVersion)"
                        try saveTriggerVersion(old)
                    }
                    target.status = .approved; target.reason = nil
                } else {
                    target.status = .rejected; target.reason = reason
                }
                removeTriggerAction(target, now: now, wakes: &wakes)
                if let goalID = target.proposedByGoal {
                    appendGoalLedgerEvent(goalID, body: (decision == .approve ? "Approved trigger " : "Rejected trigger ") + "[\(id) v\(target.shortVersion)](\(target.link))" + (reason.map { ": " + $0 } ?? "."), now: now)
                }
                try saveTriggerVersion(target)
                if decision == .reject {
                    let waiting = Set(triggerWaiters(id).map(\.goal.id)).union(target.proposedByGoal.map { [$0] } ?? [])
                    let still = approvedTriggerVersion(id)
                    for goalID in waiting.sorted() {
                        let checks = triggerWaiters(id).filter { $0.goal.id == goalID }.map { "\u{201C}\($0.check.condition)\u{201D}" }
                        var text = "The user rejected trigger \(id) version \(target.shortVersion)" + (reason.map { ". Reason: " + $0 } ?? " without a reason") + "."
                        if !checks.isEmpty {
                            text += "\nChecks waiting on it: " + checks.joined(separator: ", ") + ". "
                            text += still.map { "They keep running the approved version \($0.shortVersion)." } ?? "They won't run. Propose a changed version with ymux_propose_trigger, or remove the trigger from them; next_check_at still applies."
                        }
                        events.append((goalID, text))
                    }
                }
            case .revoke:
                guard target.status == .approved else { throw YmuxError.message("Version \(target.shortVersion) of \(id) isn't approved (it is \(target.status.rawValue))") }
                target.status = .revoked; target.decidedAt = now; target.reason = reason
                try saveTriggerVersion(target)
                stopTriggerRuns(id: id, version: target.version)
                for goalID in Set(triggerWaiters(id).map(\.goal.id)).sorted() {
                    let checks = triggerWaiters(id).filter { $0.goal.id == goalID }.map { "\u{201C}\($0.check.condition)\u{201D}" }
                    let text = "The user revoked trigger \(id) version \(target.shortVersion)" + (reason.map { ". Reason: " + $0 } ?? "") + ".\nChecks waiting on it no longer run: " + checks.joined(separator: ", ")
                        + ". Propose a changed version with ymux_propose_trigger, or remove the trigger from them; next_check_at still applies."
                    events.append((goalID, text))
                }
            case .delete:
                let waiters = triggerWaiters(id)
                guard waiters.isEmpty else { throw YmuxError.message("\(id) is still used by \(waiters.count) check\(waiters.count == 1 ? "" : "s"); remove it from them first") }
                for var v in scriptVersions(id) {
                    if v.status == .pending {
                        v.status = .superseded; v.decidedAt = now; v.reason = "Deleted before a decision"
                        removeTriggerAction(v, now: now, wakes: &wakes)
                    }
                    v.deleted = true
                    try saveTriggerVersion(v)
                }
            }
            for event in events {
                if queueGoalReview(event.goalID, reason: PromptText.neutralized(event.text), evidence: true, tracked: true, reasonLimit: 3000) != nil {
                    wakes.insert(event.goalID)
                }
            }
            try persist("trigger." + decision.rawValue)
        } catch {
            state = before
            for v in beforeVersions where triggerVersions.first(where: { $0.id == v.id }) != v { try? saveTriggerVersion(v) }
            throw error
        }
        for goalID in wakes { scheduleWatchWake(goalID) }
        // Waits switch to an approved version (or stop) on the next tick; start it now.
        if decision == .approve, systemFullyAwake?() != false { scriptTriggerTick(now: now) }
    }

    /// A replacement on the same goal immediately adds its own request. Otherwise,
    /// leave a human wait only when this was its last action (#471).
    private func removeTriggerAction(_ v: TriggerVersion, replacingOn: String? = nil, now: Date, wakes: inout Set<String>) {
        guard let action = v.humanAction, let goalID = v.proposedByGoal, let i = state.goals?.firstIndex(where: { $0.id == goalID }),
              var goal = state.goals?[i], goal.humanActions.contains(action) else { return }
        goal.humanActions.removeAll { $0 == action }
        goal.pruneActionChoices()
        goal.revision += 1; goal.updatedAt = now
        let resolved = goalID != replacingOn && goal.workState == "human" && goal.humanActions.isEmpty
        if resolved { goal.workState = goal.inferredWorkState.rawValue }
        state.goals?[i] = goal
        // An existing check already has a fallback time. Rejection has its own event.
        guard resolved, goal.checks.isEmpty, v.status != .rejected else { return }
        let outcome = v.reason ?? v.status.rawValue
        let reason = "Trigger \(v.triggerID) version \(v.shortVersion): \(outcome). No external check is set. Review the trigger and decide the next step."
        if queueGoalReview(goalID, reason: reason, evidence: true, tracked: true) != nil { wakes.insert(goalID) }
    }

    /// Older hosts removed the request without ending the human wait. Repair the
    /// saved goal on load without repeating the decision or touching the baseline.
    func recoverResolvedTriggerActions() {
        let proposers = Set(triggerVersions.compactMap { $0.status != .pending && $0.humanAction != nil ? $0.proposedByGoal : nil })
        for (i, goal) in (state.goals ?? []).enumerated() where goal.status != "done" && goal.move == nil &&
            goal.workState == "human" && goal.humanActions.isEmpty && proposers.contains(goal.id) {
            state.goals?[i].workState = goal.inferredWorkState.rawValue
            state.goals?[i].revision += 1
            if goal.checks.isEmpty, goal.reviewState == "none" {
                queueGoalReview(goal.id, reason: "The trigger approval request ended with no external check set. Review the trigger and decide the next step.", evidence: true, tracked: true)
            }
        }
    }

    // MARK: Run once

    /// The user's Run once: runs a version with arguments (a waiting check's, or ones typed in)
    /// and returns its lines or its failure, without touching any baseline. A pending version
    /// runs too: the user asked for it on its card.
    public func runTriggerOnce(id: String, version: String, args: TriggerArgs) async -> Result<[String], Error> {
        guard let v = triggerVersion(id: id, version: version) else { return .failure(YmuxError.message("No trigger \(id) version \(version.prefix(8))")) }
        guard !v.isBuiltin else { return .failure(YmuxError.message("Built-in triggers poll with Poll now on a check")) }
        guard v.status == .pending || v.status == .approved else { return .failure(YmuxError.message("Version \(v.shortVersion) is \(v.status.rawValue)")) }
        let checked: TriggerArgs
        do { checked = try v.manifest.validate(args) } catch { return .failure(error) }
        let directory = self.directory, key = "run-once@" + String(v.version.prefix(12))
        return await Task.detached { Result { try TriggerScript.run(v, args: checked, key: key, directory: directory) } }.value
    }
}

// MARK: As clients see them

@MainActor extension Coordinator {
    /// Every trigger with its versions and waits, as the Triggers tab, the phone and
    /// `trigger.list` show them: built-ins first, then script triggers by first proposal.
    /// Deleted triggers are left out. Scripts are included for the approval card and its diff.
    public func triggerList() -> HostAPI.Triggers {
        let titles = Dictionary((state.goals ?? []).map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        return HostAPI.Triggers(triggers: triggerIDs.map { id in
            let versions = BuiltinTriggers.ids.contains(id) ? BuiltinTriggers.all.filter { $0.triggerID == id } : scriptVersions(id)
            return HostAPI.Trigger(id: id, builtin: BuiltinTriggers.ids.contains(id), versions: versions.suffix(20).map { v in
                HostAPI.TriggerVersion(version: v.version, status: v.isBuiltin ? "builtin" : v.status.rawValue, title: v.manifest.title, description: v.manifest.description,
                                       params: v.manifest.params.map { HostAPI.TriggerParam(name: $0.name, type: $0.type, required: $0.required, defaultText: $0.defaultValue?.text, description: $0.description,
                                                                                            pattern: $0.pattern, maxLength: $0.maxLength, values: $0.values, min: $0.min, max: $0.max) },
                                       everySeconds: v.manifest.everySeconds, minEverySeconds: v.manifest.minEverySeconds, wake: v.manifest.wake, removalsWake: v.manifest.removalsWake,
                                       timeoutSeconds: v.manifest.timeoutSeconds, env: v.manifest.env, script: v.isBuiltin ? nil : v.script, proposedAt: v.isBuiltin ? nil : v.proposedAt,
                                       proposedByGoalID: v.proposedByGoal, proposedByGoalTitle: v.proposedByGoal.flatMap { titles[$0] }, decidedAt: v.decidedAt, reason: v.reason)
            }, waits: triggerWaiters(id).map { waiter in
                let resolution = resolve(waiter.wait)
                let runs: Bool = { if case .runs = resolution { return true }; return false }()
                let error: String? = { if case .invalidArgs(_, let message) = resolution { return message }; return runs ? waiter.wait.watch.lastError.flatMap { waiter.wait.watch.failures > 0 ? $0 : nil } : nil }()
                return HostAPI.TriggerWait(goalID: waiter.goal.id, goalTitle: waiter.goal.title, checkID: waiter.check.id, condition: waiter.check.condition,
                                           args: waiter.wait.args.mapValues(\.hostJSON), argsSummary: waiter.wait.args.summary, everySeconds: waiter.wait.everySeconds,
                                           version: waiter.wait.version.map { String($0.prefix(8)) }, approval: runs ? "approved" : resolution.word,
                                           status: runs ? Self.watchStatusWord(waiter.wait.watch) : resolution.word, lastPollAt: waiter.wait.watch.lastPollAt,
                                           baselineAt: waiter.wait.watch.baselineAt, lastError: error, running: pullRequestPollIsRunning(waiter.check),
                                           wakeQueuedAt: waiter.goal.pendingWatchWakeAt(for: waiter.check))
            })
        })
    }
}

extension TriggerValue {
    var hostJSON: HostAPI.JSONValue {
        switch self {
        case .string(let v): return .string(v)
        case .integer(let v): return .number(Double(v))
        case .boolean(let v): return .bool(v)
        case .strings(let v): return .array(v.map(HostAPI.JSONValue.string))
        }
    }
}

extension HostAPI.JSONValue {
    /// As `JSONSerialization` would give it, with whole numbers as `Int`, for `TriggerManifest.validate(json:)`.
    var triggerJSON: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .number(let v): return v.rounded() == v && abs(v) < 1e15 ? Int(v) as Any : v
        case .string(let v): return v
        case .array(let v): return v.map(\.triggerJSON)
        case .object(let v): return v.mapValues(\.triggerJSON)
        }
    }
}

/// The local host's side of the Triggers tab (`WorkspaceTriggerActions`).
@MainActor extension Coordinator {
    public var triggerListing: HostAPI.Triggers? { tracking.access(.host); return triggerList() }
    public var pendingTriggerCount: Int { tracking.access(.host); return pendingTriggerVersions.count }
    public func refreshTriggers() async throws {}
    public func decideTrigger(id: String, version: String, decision: String, reason: String?) async throws {
        guard let decision = TriggerDecision(rawValue: decision) else { throw YmuxError.message("Unknown decision \(decision)") }
        try decideTrigger(id: id, version: version, decision: decision, reason: reason)
    }
    public func runTriggerOnce(_ run: HostAPI.TriggerRunOnce) async throws -> HostAPI.TriggerRunResult {
        let args: TriggerArgs
        if let goalID = run.goalID, let checkID = run.checkID {
            guard let wait = state.goals?.first(where: { $0.id == goalID })?.checks.first(where: { $0.id == checkID })?.trigger, wait.name == run.id else {
                throw YmuxError.message("No check \(checkID) waiting on \(run.id)")
            }
            args = wait.args
        } else {
            guard let version = triggerVersion(id: run.id, version: run.version) else { throw YmuxError.message("No trigger \(run.id) version \(run.version.prefix(8))") }
            args = try version.manifest.validate(json: (run.args ?? [:]).mapValues(\.triggerJSON))
        }
        let started = Date()
        switch await runTriggerOnce(id: run.id, version: run.version, args: args) {
        case .success(let lines): return HostAPI.TriggerRunResult(lines: lines, seconds: Date().timeIntervalSince(started))
        case .failure(let error): return HostAPI.TriggerRunResult(lines: [], error: error.localizedDescription, seconds: Date().timeIntervalSince(started))
        }
    }
}
