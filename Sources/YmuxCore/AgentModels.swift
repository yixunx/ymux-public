import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum AgentProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case codex, claude, pi
    public var id: String { rawValue }
    public var title: String { switch self { case .codex: "Codex"; case .claude: "Claude Code"; case .pi: "Pi" } }
    public var terminalHosted: Bool { switch self { case .codex: false; case .claude, .pi: true } }
    public var symbol: String { switch self { case .codex: "terminal.fill"; case .claude: "sun.max.fill"; case .pi: "circle.grid.2x2.fill" } }
}
public struct ModelChoice: Codable, Hashable, Identifiable, Sendable {
    public var provider: AgentProvider
    public var model: String
    public var effort: String
    public var id: String { "\(provider.rawValue)/\(model)/\(effort)" }
    public var label: String { "\(provider.title) · \(model) · \(effort.isEmpty ? "default effort" : effort)" }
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
/// A client's model settings on a remote host (#273, `HostAPI.ModelSettings`): the choices
/// it turned off and its default. The host leaves `disabled` out of what new work can use
/// and starts work without a choice on `defaultModel` when it can run it.
public struct ClientModelSettings: Codable, Equatable {
    public var disabled: [ModelChoice]
    public var enabledPi: [ModelChoice]?
    public var defaultModel: ModelChoice?
    public init(disabled: [ModelChoice], defaultModel: ModelChoice?, enabledPi: [ModelChoice]? = nil) { self.disabled = disabled; self.defaultModel = defaultModel; self.enabledPi = enabledPi }
}
extension Settings {
    /// What this Mac sends its remote hosts (#273): the catalog's choices it doesn't allow,
    /// and its default. A choice only a host's catalog has isn't in `disabled`, so it stays on there.
    public var modelsForRemoteHosts: ClientModelSettings {
        let choices = (modelCatalog ?? []).flatMap(\.choices)
        let allowed = Set(allowedModels ?? choices.filter { $0.provider != .pi })
        return ClientModelSettings(disabled: choices.filter { !allowed.contains($0) }, defaultModel: defaultModel,
                                   enabledPi: choices.filter { $0.provider == .pi && allowed.contains($0) })
    }
}
extension Settings {
    public func modelsForRemoteHost(_ id: String) -> ClientModelSettings {
        var result = modelsForRemoteHosts
        let local = Set((modelCatalog ?? []).filter { $0.provider == .pi }.map(\.model))
        let hostOnly = (remotePiModels?[id] ?? []).filter { $0.provider == .pi && !local.contains($0.model) }
        result.enabledPi = Array(Set((result.enabledPi ?? []) + hostOnly)).sorted { $0.id < $1.id }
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
            do { let models = try await Task.detached { try ClaudeCatalog.load(executable: executable) }.value; catalog.removeAll { $0.provider == .claude }; catalog += models }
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
        state.settings.modelCatalog = catalog
        do { try persist("models.refreshed") } catch { failures.append(error.localizedDescription) }
        if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
        return failures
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
        func resolveModel(_ requested: ModelChoice?) throws -> ModelChoice? { try view.resolveModel(requested) }
    func requestedModel(_ args: Object) throws -> ModelChoice? {
        guard args["provider"] != nil || args["model"] != nil || args["effort"] != nil else { return try resolveModel(nil) }
        guard let provider = AgentProvider(rawValue: string(args["provider"])) else { throw YmuxError.message("Specify provider, model and effort from ymux_list_models") }
        return try resolveModel(ModelChoice(provider: provider, model: string(args["model"]), effort: string(args["effort"])))
    }
    /// What `ymux_list_models` returns: the supported combinations, with the one an agent started
    /// without a choice runs on marked `default` (#464).
    var modelOptions: [Object] {
        let fallback = defaultModelChoice
        return availableModelChoices.map { choice in
            var option: Object = ["provider": choice.provider.rawValue, "model": choice.model, "effort": choice.effort]
            if choice == fallback { option["default"] = true }
            return option
        }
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
            guard availableModelChoices.contains(choice) else { throw YmuxError.message("Choose an enabled model and supported effort in Settings") }; return choice
        }
        let catalog = state.settings.modelCatalog ?? []
        let preferred = catalog.first { $0.provider == .codex && ($0.model == state.settings.model || (state.settings.model.isEmpty && $0.isDefault)) }
        guard let choice = availableModelChoices.first(where: { $0.model == preferred?.model && $0.effort == preferred?.defaultEffort }) ?? availableModelChoices.first else { throw YmuxError.message("Enable at least one supported model and effort in Settings; refresh capabilities if the catalog is empty") }
        return choice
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
