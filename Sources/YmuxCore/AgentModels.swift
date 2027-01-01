import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum AgentProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case codex, claude, pi, agy
    public var id: String { rawValue }
    public var title: String { switch self { case .codex: "Codex"; case .claude: "Claude Code"; case .pi: "Pi"; case .agy: "Antigravity" } }
    public var supportsHibernation: Bool { switch self { case .claude, .agy, .pi, .codex: true } }
    /// Interactive PTY terminal + HTTP plugin callback loop (Claude Code, Pi).
    /// Codex uses app-server RPC; Antigravity uses direct ACP JSON-RPC over stdio.
    public var terminalHosted: Bool { switch self { case .codex, .agy: false; case .claude, .pi: true } }
    /// Protocol-driven native session timeline (no embedded Ghostty terminal during runs).
    public var usesNativeFeed: Bool { self == .agy }
    /// Supports switching between Terminal and Chat UI. Antigravity always uses Chat UI.
    public var canUsePanel: Bool { self != .agy }
    /// Direct ACP stdio JSON-RPC client owned by `YmuxCore`.
    public var usesACP: Bool { self == .agy }
    public var supportsNativeApprovals: Bool { self == .codex || self == .agy }
    public var symbol: String { switch self { case .codex: "terminal.fill"; case .claude: "sun.max.fill"; case .pi: "circle.grid.2x2.fill"; case .agy: "sparkles" } }
}
public struct ModelChoice: Codable, Hashable, Identifiable, Sendable {
    public var provider: AgentProvider
    public var model: String
    public var effort: String
    public var id: String { "\(provider.rawValue)/\(model)/\(effort)" }
    fileprivate var effortLabel: String { effort.isEmpty ? "default effort" : effort }
    public var label: String { "\(provider.title) · \(model) · \(effortLabel)" }
    public var shortLabel: String { "\(model) · \(effort.isEmpty ? "default" : effort)" }
    public init(provider: AgentProvider, model: String, effort: String) { self.provider = provider; self.model = model; self.effort = effort }
}
public struct ModelCapability: Codable, Identifiable, Equatable {
    public var provider: AgentProvider
    public var model: String
    public var name: String
    public var efforts: [String]
    public var defaultEffort: String
    public var isDefault: Bool
    /// Kept after Claude Code stopped listing it (#503): `initialize` lists its aliases, so when an
    /// alias moves to a newer model the older ID leaves the list, though Claude Code still runs it.
    /// Kept while settings or unarchived work name it, with the efforts last known; nil once listed.
    public var retained: Bool?
    public var isRetained: Bool { retained == true }
    public var id: String { "\(provider.rawValue)/\(model)" }
    public init(provider: AgentProvider, model: String, name: String, efforts: [String], defaultEffort: String, isDefault: Bool) {
        self.provider = provider; self.model = model; self.name = name; self.efforts = efforts; self.defaultEffort = defaultEffort; self.isDefault = isDefault
    }
    public var choices: [ModelChoice] { efforts.map { ModelChoice(provider: provider, model: model, effort: $0) } }
    public static func codex(_ rows: [Object]) -> [Self] {
        rows.compactMap { row in
            let model = string(row["model"]); guard !model.isEmpty else { return nil }
            let efforts = (row["supportedReasoningEfforts"] as? [Object] ?? []).map { string($0["reasoningEffort"]) }.filter { !$0.isEmpty }
            return Self(provider: .codex, model: model, name: string(row["displayName"]), efforts: efforts.isEmpty ? [""] : efforts, defaultEffort: string(row["defaultReasoningEffort"]), isDefault: row["isDefault"] as? Bool ?? false)
        }
    }
    public static func claude(_ rows: [Object]) -> [Self] {
        var seen: Set<String> = []
        return rows.compactMap { row in
            let model = string(row["resolvedModel"]).isEmpty ? string(row["value"]) : string(row["resolvedModel"])
            guard !model.isEmpty, seen.insert(model).inserted else { return nil }
            let efforts = row["supportedEffortLevels"] as? [String] ?? []
            return Self(provider: .claude, model: model, name: string(row["displayName"]), efforts: efforts.isEmpty ? [""] : efforts, defaultEffort: efforts.contains("high") ? "high" : efforts.first ?? "", isDefault: string(row["value"]) == "default")
        }
    }
}
extension ModelCapability {
    /// The Claude catalog after a refresh (#503): what the CLI lists, then each model of `previous`
    /// that it no longer lists and `referenced` still names, marked `retained`. A model the CLI lists
    /// again loses the mark; one nothing names any more is left out.
    static func claudeCatalog(listed: [Self], previous: [Self], referenced: Set<String>) -> [Self] {
        let ids = Set(listed.map(\.model))
        return listed + previous.filter { $0.provider == .claude && !ids.contains($0.model) && referenced.contains($0.model) }.map {
            var kept = $0; kept.retained = true; kept.isDefault = false; return kept
        }
    }
}
extension Snapshot {
    /// The models of `provider` that settings or unfinished work name (#503): the default, Quick chat
    /// and Ask aside models, the allowlist, a remote host's Mac default, scheduled goals, open goals'
    /// lead choices, unarchived sessions (leads and workers) and local tasks still being run.
    func referencedModels(_ provider: AgentProvider) -> Set<String> {
        var choices: [ModelChoice?] = [settings.defaultModel, settings.quickChatModel, settings.sideChatModel, settings.clientModels?.defaultModel]
        choices += (settings.allowedModels ?? []).map { $0 }
        choices += (scheduledGoals ?? []).map(\.modelChoice)
        for goal in goals ?? [] where goal.status != "done" { choices += [goal.ownerModelChoice, goal.ownerReplacementModelChoice] }
        choices += sessions.filter { !$0.archived && !$0.isHistoryOnly }.map(\.modelChoice)
        choices += (localTaskRuns ?? []).filter { !$0.stage.isFinal }.map(\.model)
        return Set(choices.compactMap { $0 }.filter { $0.provider == provider }.map(\.model))
    }
}
/// A client's model settings on a remote host (#273, `HostAPI.ModelSettings`): the choices
/// it turned off and its default. The host leaves `disabled` out of what new work can use
/// and starts work without a choice on `defaultModel` when it can run it.
public struct ClientModelSettings: Codable, Equatable {
    public var disabled: [ModelChoice]
    public var enabledPi: [ModelChoice]?
    public var enabledAgy: [ModelChoice]?
    public var defaultModel: ModelChoice?
    /// `Settings.panelProviders` on the Mac.
    public var panelProviders: [AgentProvider]?
    public init(disabled: [ModelChoice], defaultModel: ModelChoice?, enabledPi: [ModelChoice]? = nil, enabledAgy: [ModelChoice]? = nil) { self.disabled = disabled; self.defaultModel = defaultModel; self.enabledPi = enabledPi; self.enabledAgy = enabledAgy }
}
extension Settings {
    /// What this Mac sends its remote hosts (#273): the catalog's choices it doesn't allow,
    /// and its default. A choice only a host's catalog has stays on there except for Pi and agy.
    public var modelsForRemoteHosts: ClientModelSettings {
        let choices = (modelCatalog ?? []).flatMap(\.choices)
        let allowed = Set(allowedModels ?? choices.filter { $0.provider != .pi && $0.provider != .agy })
        var models = ClientModelSettings(disabled: choices.filter { !allowed.contains($0) }, defaultModel: defaultModel,
                                         enabledPi: choices.filter { $0.provider == .pi && allowed.contains($0) },
                                         enabledAgy: choices.filter { $0.provider == .agy && allowed.contains($0) })
        models.panelProviders = panelProviders
        return models
    }
    /// Whether this provider's new agents open in Chat UI. A remote host follows the Mac's choice.
    public func opensInPanel(_ provider: AgentProvider) -> Bool {
        provider.canUsePanel && (clientModels.map(\.panelProviders) ?? panelProviders)?.contains(provider) == true
    }
    public mutating func setOpensInPanel(_ provider: AgentProvider, _ panel: Bool) {
        let chosen = AgentProvider.allCases.filter { $0.canUsePanel && ($0 == provider ? panel : panelProviders?.contains($0) == true) }
        panelProviders = chosen.isEmpty ? nil : chosen
    }
}
extension Settings {
    public func modelsForRemoteHost(_ id: String) -> ClientModelSettings {
        var result = modelsForRemoteHosts
        let local = Set((modelCatalog ?? []).filter { $0.provider == .pi }.map(\.model))
        let hostOnly = (remotePiModels?[id] ?? []).filter { $0.provider == .pi && !local.contains($0.model) }
        result.enabledPi = Array(Set((result.enabledPi ?? []) + hostOnly)).sorted { $0.id < $1.id }
        let localAgy = Set((modelCatalog ?? []).filter { $0.provider == .agy }.flatMap(\.choices))
        let agy = (remoteAgyModels?[id] ?? []).filter { $0.provider == .agy && !localAgy.contains($0) }
        result.enabledAgy = Array(Set((result.enabledAgy ?? []) + agy)).sorted { $0.id < $1.id }
        return result
    }
}
public struct ConversationBinding: Codable, Equatable {
    public var provider: AgentProvider
    public var threadID: String
    public var transcriptPath: String
    public var time: Date
}

extension Pipe {
    /// A write after the reader has gone (a CLI that ends before it reads its input) throws,
    /// instead of ending ymux with SIGPIPE.
    func throwsWithoutReader() {
        #if canImport(Darwin)
        _ = fcntl(fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        #else
        _ = ignoreBrokenPipes
        #endif
    }
}

/// A capability query only: no user turn, tools, conversation persistence or
/// changes to the user's Claude configuration. Runs off the main actor.
enum ClaudeCatalog {
    static var defaultExecutable: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? home + "/.local/bin/claude"
    }
    static func load(executable: String) throws -> [ModelCapability] {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--no-session-persistence", "--tools", "", "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}", "--setting-sources", ""]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        process.environment = try ShellEnvironment.load()
        input.throwsWithoutReader()
        try process.run()
        defer { try? input.fileHandleForWriting.close(); if process.isRunning { process.terminate() }; try? output.fileHandleForReading.close() }
        try input.fileHandleForWriting.write(contentsOf: Data("{\"type\":\"control_request\",\"request_id\":\"ymux-catalog\",\"request\":{\"subtype\":\"initialize\"}}\n".utf8))
        let deadline = Date().addingTimeInterval(45); var buffer = Data()
        while Date() < deadline {
            var fd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            if poll(&fd, 1, 200) <= 0 {
                if process.isRunning { continue }
                // It may have answered and ended after that poll: read what it left first.
                fd.revents = 0
                if poll(&fd, 1, 0) <= 0 { break }
            }
            let data = output.fileHandleForReading.availableData; if data.isEmpty { break }; buffer.append(data)
            guard buffer.count < 4_000_000 else { throw YmuxError.message("Claude capability response is too large") }
            while let newline = buffer.firstIndex(of: 10) {
                let line = buffer[..<newline]; buffer.removeSubrange(...newline)
                guard let body = try? JSONSerialization.jsonObject(with: line) as? Object, string(body["type"]) == "control_response" else { continue }
                let response = object(body["response"])
                guard string(response["subtype"]) == "success" else { throw YmuxError.message("Claude could not load its model capabilities. Check its login in a terminal.") }
                let models = ModelCapability.claude(object(response["response"])["models"] as? [Object] ?? [])
                guard !models.isEmpty else { throw YmuxError.message("This Claude CLI did not report supported models") }; return models
            }
        }
        throw YmuxError.message("Claude capability query did not finish; check the installed CLI and login")
    }
}

extension Coordinator {
    public var availableModelChoices: [ModelChoice] { view.availableModelChoices }
    public var claudeExecutable: String { Settings.toolPath(state.settings.claudeExecutable ?? ClaudeCatalog.defaultExecutable) }
    public func refreshModelCatalog() async { _ = await refreshModelCatalogReportingFailures() }
    /// Missing CLIs are normal; only an attempted discovery or persistence failure is reported.
    func refreshModelCatalogReportingFailures() async -> [String] {
        var catalog = state.settings.modelCatalog ?? []; var failures: [String] = []
        if client.connected {
            do {
                let models = try await loadCodexModelCatalog()
                catalog.removeAll { $0.provider == .codex }; catalog += models
            } catch { failures.append("Codex: \(error.localizedDescription)") }
        }
        let executable = claudeExecutable
        if FileManager.default.isExecutableFile(atPath: executable) {
            do {
                let models = try await Task.detached {
                    _ = ClaudeCLICapabilities.detect(executable: executable, environment: (try? ShellEnvironment.load()) ?? [:])
                    return try ClaudeCatalog.load(executable: executable)
                }.value
                // Read after the await: what's named now, in the catalog it would replace (#503).
                let previous = state.settings.modelCatalog ?? []
                catalog.removeAll { $0.provider == .claude }
                catalog += ModelCapability.claudeCatalog(listed: models, previous: previous, referenced: state.referencedModels(.claude))
            }
            catch { failures.append("Claude: \(error.localizedDescription)") }
        }
        do {
            let setting = state.settings.piExecutable
            let discovery = try await Task.detached { () throws -> (String, [ModelCapability]?) in
                let environment = try ShellEnvironment.load()
                let executable = setting.map(Settings.toolPath) ?? PiCatalog.executable(environment: environment)
                guard FileManager.default.isExecutableFile(atPath: executable) else { return (executable, nil) }
                return (executable, try PiCatalog.load(executable: executable, environment: environment))
            }.value
            if let models = discovery.1 {
                if setting == nil { state.settings.piExecutable = discovery.0 }
                catalog.removeAll { $0.provider == .pi }; catalog += models
            }
        } catch PiCatalog.DiscoveryError.noModelsConfigured {
            // A successful empty registry means no Pi provider is configured yet.
            catalog.removeAll { $0.provider == .pi }
        } catch { failures.append("Pi: \(error.localizedDescription)") }
        let agy = agyExecutable
        if FileManager.default.isExecutableFile(atPath: agy) {
            do {
                let models = try await Task.detached { try AgyCatalog.load(executable: agy, environment: ShellEnvironment.load(), forceRefresh: true) }.value
                catalog.removeAll { $0.provider == .agy }; catalog += models
            } catch { failures.append("Antigravity: \(error.localizedDescription)") }
        } else if catalog.contains(where: { $0.provider == .agy }) {
            if let problem = providerProblem(.agy) { failures.append(problem) }
        }
        // On a host, the Mac's Pi and Antigravity opt-ins take precedence over its local allowlist.
        let allowed = Set(state.settings.allowedModels ?? []).union(state.settings.clientModels?.enabledPi ?? []).union(state.settings.clientModels?.enabledAgy ?? [])
        let previouslyAllowed = availableModelChoices.filter { allowed.contains($0) }
        state.settings.modelCatalog = catalog
        do { try persist("models.refreshed") } catch { failures.append(error.localizedDescription) }
        // Settings that name a model the catalog lost, said now rather than when a lead fails (#503).
        let offered = Set(catalog.flatMap(\.choices))
        let dropped = previouslyAllowed.filter { !offered.contains($0) }
        let problems = view.modelProblems(dropped: dropped)
        // Each refresh (every launch and reconnect) finds them again: the alert repeats only what's new.
        let unseen = problems.filter { !shownModelProblems.contains($0) }
        // The next refresh has no drop to report. Don't repeat its actions as standalone problems.
        shownModelProblems = Set(problems)
        if !dropped.isEmpty { shownModelProblems.formUnion(view.modelSettingProblems) }
        if !failures.isEmpty || !unseen.isEmpty { errorMessage = (failures + unseen).joined(separator: "\n") }
        // A goal whose lead couldn't start may start now (#503).
        for goal in state.goals ?? [] where goal.status != "done" && goal.ownerSetupError != nil && goal.automaticOwner == true { scheduleGoalWork(goal.id) }
        return failures + problems
    }
    func loadCodexModelCatalog() async throws -> [ModelCapability] {
        var rows: [Object] = []; var cursor: String?; var seen: Set<String> = []
        repeat {
            var params: Object = ["limit": 100, "includeHidden": false]; if let cursor { params["cursor"] = cursor }
            let result = try await client.call("model/list", params)
            rows += result["data"] as? [Object] ?? []
            cursor = result["nextCursor"] as? String
            if let cursor, !seen.insert(cursor).inserted { throw YmuxError.message("Codex repeated a model catalog page") }
        } while cursor != nil
        let models = ModelCapability.codex(rows)
        guard !models.isEmpty else { throw YmuxError.message("No Codex models reported") }
        return models
    }
        public var defaultModelChoice: ModelChoice? { view.defaultModelChoice }
    public func unavailableReason(_ choice: ModelChoice) -> String { view.unavailableReason(choice) }
        func resolveModel(_ requested: ModelChoice?) throws -> ModelChoice? { try view.resolveModel(requested) }
    func requestedModel(_ args: Object) throws -> ModelChoice? {
        guard args["provider"] != nil || args["model"] != nil || args["effort"] != nil else { return try resolveModel(nil) }
        guard let provider = AgentProvider(rawValue: string(args["provider"])) else { throw YmuxError.message("Specify provider, model and effort from ymux_list_models") }
        return try resolveModel(ModelChoice(provider: provider, model: string(args["model"]), effort: string(args["effort"])))
    }
    /// Group enabled choices in first-seen order without inferring combinations.
    static func groupedModels(_ choices: [ModelChoice]) -> [Object] {
        struct Key: Hashable { let provider: AgentProvider; let model: String }
        var order: [Key] = [], efforts: [Key: [String]] = [:]
        for choice in choices {
            let key = Key(provider: choice.provider, model: choice.model)
            if efforts[key] == nil { order.append(key) }
            efforts[key, default: []].append(choice.effort)
        }
        return order.map { ["provider": $0.provider.rawValue, "model": $0.model, "efforts": efforts[$0] ?? []] }
    }
    static func modelTriple(_ choice: ModelChoice) -> Object {
        ["provider": choice.provider.rawValue, "model": choice.model, "effort": choice.effort]
    }
    var modelOptions: Object {
        var options: Object = ["models": Self.groupedModels(availableModelChoices), "default": defaultModelChoice.map(Self.modelTriple) as Any? ?? NSNull()]
        if let usageLimits { options["usage_limits"] = usageLimits.agentFields }
        return options
    }
    public var modelOptionsForAgents: String { jsonText(modelOptions) }
}

extension WorkspaceView {
    public var availableModelChoices: [ModelChoice] {
        track(.modelChoices)
        if let remote = storage.modelChoices { return remote }
        // Cached per state version: track its input every time, not only when it's worked out.
        track(.settings)
        return caches.availableModelChoices(settings: storage.state._settings)
    }
    func resolveModel(_ requested: ModelChoice?) throws -> ModelChoice? {
        // A remote host follows its Mac's default when it can run it (#273), else its own.
        if requested == nil, let preferred = state.settings.clientModels?.defaultModel, availableModelChoices.contains(preferred) { return preferred }
        if let choice = requested ?? state.settings.defaultModel {
            guard availableModelChoices.contains(choice) else {
                throw YmuxError.message((requested == nil ? "The default model, \(choice.label), " : choice.label + " ") + unavailableReason(choice) + ". Choose an enabled model and supported effort in Settings → Models.")
            }
            return choice
        }
        let catalog = state.settings.modelCatalog ?? []
        let preferred = catalog.first { $0.provider == .codex && ($0.model == state.settings.model || (state.settings.model.isEmpty && $0.isDefault)) }
        guard let choice = availableModelChoices.first(where: { $0.model == preferred?.model && $0.effort == preferred?.defaultEffort }) ?? availableModelChoices.first else { throw YmuxError.message("Enable at least one supported model and effort in Settings; refresh capabilities if the catalog is empty") }
        return choice
    }
    /// Why `choice` can't start work (#503), to follow its label: "is no longer offered by Claude Code".
    public func unavailableReason(_ choice: ModelChoice) -> String {
        let listed = (state.settings.modelCatalog ?? []).first { $0.provider == choice.provider && $0.model == choice.model }
        let reason = listed == nil ? "is no longer offered by \(choice.provider.title)"
            : !listed!.efforts.contains(choice.effort) ? "no longer supports effort \(choice.effort.isEmpty ? "default" : choice.effort)"
            : "isn't enabled in Settings → Models"
        return reason
    }
    /// Model settings that name a choice that can't start work (#503): the default, Quick chat and
    /// Ask aside models, and scheduled goals. Each says what to change.
    public var modelSettingProblems: [String] { modelProblems(dropped: []) }

    /// Fold each affected setting into the notice for the exact choice it lost (#504).
    /// An empty first catalog tells us nothing, but losing the last known model does.
    func modelProblems(dropped: [ModelChoice]) -> [String] {
        let settings = state.settings, catalog = settings.modelCatalog ?? []
        guard !catalog.isEmpty || !dropped.isEmpty else { return [] }
        let available = Set(availableModelChoices), lost = Set(dropped)
        var problems: [String] = []
        var actions: [(choice: ModelChoice, text: String)] = []
        func check(_ choice: ModelChoice?, _ subject: String, _ action: String) {
            guard let choice, !available.contains(choice) else { return }
            if lost.contains(choice) {
                actions.append((choice, "\(subject) is set to \(choice.effortLabel). \(action)"))
            } else if !catalog.isEmpty {
                problems.append("\(subject) is set to \(choice.label), which \(unavailableReason(choice)). \(action)")
            }
        }
        check(settings.defaultModel, "The default model", "Choose a new default in Settings → Models.")
        check(settings.quickChatModel, "Quick chat", "Choose another model or effort in Quick chat or keep using the default.")
        check(settings.sideChatModel, "Ask aside", "Choose another model or effort in Ask aside or keep using the default.")
        for goal in state.scheduledGoals ?? [] where goal.enabled {
            check(goal.modelChoice, "Scheduled goal “\(goal.title)”", "Choose another model or effort in Scheduled.")
        }
        guard !dropped.isEmpty else { return problems }
        if let choice = settings.clientModels?.defaultModel, lost.contains(choice) {
            actions.append((choice, "The Mac’s default is set to \(choice.effortLabel). Choose a supported default in Settings → Models on the Mac."))
        }
        for goal in state.goals ?? [] where goal.status != "done" {
            // A lead can change models after the goal was created. Ignore its stale initial choice.
            let owner = session(goal.managerID)
            let lead = owner?.coordinatorGoalID == goal.id ? owner?.modelChoice : nil
            guard let choice = goal.ownerReplacementModelChoice ?? lead ?? goal.ownerModelChoice, lost.contains(choice) else { continue }
            let action: String
            if lead == choice && goal.ownerReplacementModelChoice == nil && owner?.archived == false {
                action = "Use Change model… on the lead to select another model or effort."
            } else if catalog.contains(where: { $0.provider == choice.provider }), let fallback = defaultModelChoice {
                action = "The next lead will use the default (\(fallback.label)). Change the default in Settings → Models if needed."
            } else {
                action = "Check the provider and choose a supported default in Settings → Models."
            }
            actions.append((choice, "Goal “\(goal.title)” requests \(choice.effortLabel) for its lead. \(action)"))
        }
        func efforts(_ choices: [ModelChoice]) -> String {
            let labels = choices.map(\.effortLabel)
            guard let last = labels.last else { return "none" }
            if labels.count == 1 { return last }
            return labels.dropLast().joined(separator: ", ") + (labels.count > 2 ? ", and " : " and ") + last
        }
        var reported = Set<String>()
        for choice in dropped {
            let name = "\(choice.provider.title) · \(choice.model)"
            guard reported.insert(name).inserted else { continue }
            func matches(_ other: ModelChoice) -> Bool { other.provider == choice.provider && other.model == choice.model }
            let removed = efforts(dropped.filter(matches))
            let change: String
            if let model = catalog.first(where: { $0.provider == choice.provider && $0.model == choice.model }) {
                let remaining = efforts(model.choices)
                let supported = model.efforts.count == 1 ? "The remaining effort is \(remaining)." : "Remaining efforts are \(remaining)."
                change = "\(name) is still available. It no longer supports \(removed). \(supported)"
            } else {
                change = "\(name) is no longer offered. You had enabled \(removed)."
            }
            let steps = actions.filter { matches($0.choice) }.map(\.text)
            problems.append(change + " " + (steps.isEmpty ? "No action needed." : steps.joined(separator: " ")))
        }
        return problems
    }
    /// What an agent started without a model choice runs on: the Settings
    /// default, else Codex's default model. Nil when that can't start.
    public var defaultModelChoice: ModelChoice? { (try? resolveModel(nil)) ?? nil }
}

/// Presentation groups for pi model menus; vendor prefixes remain part of every ID.
public struct ModelGroup: Identifiable {
    public var title: String
    public var choices: [ModelChoice]
    public var id: String { title }
    public static func groups(_ choices: [ModelChoice]) -> [ModelGroup] {
        var groups: [ModelGroup] = []
        for choice in choices {
            let title = choice.provider == .pi ? String(choice.model.split(separator: "/").first ?? "") : choice.provider.title
            if let i = groups.firstIndex(where: { $0.title == title }) { groups[i].choices.append(choice) }
            else { groups.append(ModelGroup(title: title, choices: [choice])) }
        }
        return groups
    }
}
public extension ModelCapability {
    var vendor: String { provider == .pi ? String(model.split(separator: "/").first ?? "") : provider.title }
}
