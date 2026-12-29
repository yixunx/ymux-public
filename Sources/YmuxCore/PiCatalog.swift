import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// pi owns credentials, model resolution and thinking-level metadata. Discovery makes no turn.
enum PiCatalog {
    enum DiscoveryError: LocalizedError {
        case noModelsConfigured
        var errorDescription: String? { "Pi has no available models. Configure a provider with pi's /login or an API key in the login shell, then refresh capabilities." }
    }
    static let thinkingLevels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
    static func executable(environment: [String: String]) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = (environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/pi" }
        return (paths + [home + "/.local/bin/pi", "/opt/homebrew/bin/pi", "/usr/local/bin/pi"]).first { FileManager.default.isExecutableFile(atPath: $0) } ?? home + "/.local/bin/pi"
    }
    struct Version: Equatable {
        let major: Int, minor: Int, patch: Int
        init(_ output: String) throws {
            let parts = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".").compactMap { Int($0) }
            guard parts.count == 3 else { throw YmuxError.message("Could not read pi's version. Select the pi coding-agent CLI (1.5.2 or newer) in Settings → Advanced.") }
            major = parts[0]; minor = parts[1]; patch = parts[2]
            guard (major, minor, patch) >= (1, 5, 2) else { throw YmuxError.message("pi \(output.trimmingCharacters(in: .whitespacesAndNewlines)) is too old. ymux requires pi 1.5.2 or newer; run `pi update`.") }
        }
    }
    static func version(executable: String, environment: [String: String]) throws -> Version {
        try Version(query(executable: executable, arguments: ["--version"], environment: environment))
    }
    /// A bounded, noninteractive CLI query. stderr is deliberately not returned: extensions
    /// and auth commands can log sensitive configuration there.
    static func query(executable: String, arguments: [String], input: String? = nil, environment: [String: String], cli: String = "pi", timeout: TimeInterval = 45, until: ((String) -> Bool)? = nil) throws -> String {
        let process = Process(), output = Pipe(), stdin = Pipe()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.environment = environment; process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = stdin; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        stdin.throwsWithoutReader()
        try process.run()
        defer { try? stdin.fileHandleForWriting.close(); if process.isRunning { process.terminate() }; try? output.fileHandleForReading.close() }
        if let input { try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8)) } else { try? stdin.fileHandleForWriting.close() }
        var bytes = Data(); let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            var fd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            if poll(&fd, 1, 100) > 0 {
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { return String(decoding: bytes, as: UTF8.self) }
                bytes.append(chunk)
                guard bytes.count < 8_000_000 else { throw YmuxError.message("\(cli) model response is too large") }
                let text = String(decoding: bytes, as: UTF8.self)
                if until?(text) == true { return text }
            } else if !process.isRunning {
                // It may have answered and ended after that poll: read what it left first. Without
                // an end of file, something it started still holds the pipe open.
                fd.revents = 0
                if poll(&fd, 1, 0) <= 0 { return String(decoding: bytes, as: UTF8.self) }
            }
        }
        throw YmuxError.message("\(cli)'s capability query timed out. Check \(cli)'s CLI and login in a terminal.")
    }
    static func load(executable: String, environment: [String: String]) throws -> [ModelCapability] {
        _ = try version(executable: executable, environment: environment)
        // Ask the installed pi for exact thinking levels; discovery never enables models.
        let extensionFile = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-pi-models-\(UUID().uuidString).ts")
        let levelsFile = extensionFile.appendingPathExtension("json")
        try ("const levelsPath = " + jsonText(levelsFile.path) + ";\n" + discoveryExtension).write(to: extensionFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: extensionFile); try? FileManager.default.removeItem(at: levelsFile) }
        let output = try query(executable: executable, arguments: ["--mode", "rpc", "--no-session", "-e", extensionFile.path],
                               input: "{\"type\":\"get_available_models\",\"id\":\"ymux-models\"}\n", environment: environment,
                               until: { text in text.split(separator: "\n").contains { line in
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object else { return false }
            return string(row["command"]) == "get_available_models"
        } })
        let metadata = (try? String(contentsOf: levelsFile, encoding: .utf8)) ?? ""
        do { return try parse(metadata + "\n" + output) }
        catch {
            // The table is a fallback for an unavailable/malformed RPC model response.
            // Keep pi's own thinking levels rather than guessing extended capabilities.
            guard !metadata.isEmpty else { throw error }
            let table = try query(executable: executable, arguments: ["--list-models"], environment: environment)
            let models = parseList(table)
            guard !models.isEmpty else { throw error }
            return try parse(metadata + "\n" + jsonText(["command": "get_available_models", "success": true, "data": ["models": models]]))
        }
    }
    static func parseList(_ table: String) -> [Object] {
        let plain = table.replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression)
        return plain.split(separator: "\n").compactMap { line in
            let cells = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard cells.count == 6, ["yes", "no"].contains(cells[4]), ["yes", "no"].contains(cells[5]) else { return nil }
            return ["provider": cells[0], "id": cells[1], "name": cells[1], "reasoning": cells[4] == "yes"]
        }
    }
    static func parse(_ output: String) throws -> [ModelCapability] {
        let rows = output.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? Object }
        guard let response = rows.last(where: { string($0["command"]) == "get_available_models" }), response["success"] as? Bool == true else {
            throw YmuxError.message("pi could not load available models. Run pi and configure a provider with /login or an API key, then refresh capabilities.")
        }
        guard let metadata = rows.last(where: { string($0["type"]) == "ymux_model_levels" }) else {
            throw YmuxError.message("pi's model discovery extension did not connect. Check extension errors in pi's terminal, then refresh capabilities.")
        }
        let levels = object(metadata["levels"])
        guard let models = object(response["data"])["models"] as? [Object] else { throw YmuxError.message("pi returned an invalid model response") }
        guard !models.isEmpty else { throw DiscoveryError.noModelsConfigured }
        var seen: Set<String> = []
        return models.compactMap { row in
            let vendor = string(row["provider"]), id = string(row["id"]), model = vendor + "/" + id
            guard !vendor.isEmpty, !id.isEmpty, seen.insert(model).inserted else { return nil }
            let efforts = levels[model] as? [String] ?? supportedThinking(row)
            return ModelCapability(provider: .pi, model: model, name: string(row["name"]), efforts: efforts, defaultEffort: efforts.contains("medium") ? "medium" : efforts.first ?? "off", isDefault: false)
        }.sorted { $0.model < $1.model }
    }
    static func supportedThinking(_ row: Object) -> [String] {
        guard row["reasoning"] as? Bool == true else { return ["off"] }
        let map = object(row["thinkingLevelMap"])
        return thinkingLevels.filter { level in !(map[level] is NSNull) && (!["xhigh", "max"].contains(level) || map[level] != nil) }
    }
    static let discoveryExtension = #"""
    import { writeFileSync } from "node:fs";
    import { getSupportedThinkingLevels } from "@earendil-works/pi-ai";
    export default function(pi) {
      pi.on("session_start", async (_event, ctx) => {
        const models = await ctx.modelRegistry.getAvailable();
        const levels = Object.fromEntries(models.map(m => [m.provider + "/" + m.id, getSupportedThinkingLevels(m)]));
        writeFileSync(levelsPath, JSON.stringify({type: "ymux_model_levels", levels}), {mode: 0o600});
      });
    }
    """#
}

extension Coordinator {
    public var piExecutable: String { Settings.toolPath(state.settings.piExecutable ?? PiCatalog.executable(environment: ProcessInfo.processInfo.environment)) }
}
