import Foundation

/// Use only the official CLI's noninteractive queries. Never inspect its credentials.
enum AgyCatalog {
    static let moveUnavailable = "The destination can't run Antigravity. Install agy 1.6.4 or newer and sign in there before moving this goal."
    static let efforts = ["none", "low", "medium", "high", "xhigh", "max"]
    static var executable: String { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path }

    private static let cacheLock = NSLock()
    private static var cache: [String: (loadedAt: Date, models: [ModelCapability])] = [:]
    private static let cacheTTL: TimeInterval = 300

    static func clearCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheLock.unlock()
    }

    static func choice(_ id: String, effort: String? = nil) -> ModelChoice? {
        guard id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil else { return nil }
        let suffix = efforts.first { id.hasSuffix("-" + $0) }
        let model = suffix.map { String(id.dropLast($0.count + 1)) } ?? id
        let level = effort.flatMap { efforts.contains($0) ? $0 : nil } ?? suffix ?? ""
        return ModelChoice(provider: .agy, model: model, effort: level)
    }

    static func parse(_ output: String) throws -> [ModelCapability] {
        var rows = [ModelCapability]()
        for line in output.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "\t")
            guard pair.count == 2, let choice = choice(String(pair[0])) else { continue }
            if let i = rows.firstIndex(where: { $0.model == choice.model }) {
                if !rows[i].efforts.contains(choice.effort) { rows[i].efforts.append(choice.effort) }
            } else {
                let name = String(pair[1]).replacingOccurrences(of: #" \((None|Low|Medium|High|Xhigh|XHigh|Max)\)$"#, with: "", options: .regularExpression)
                rows.append(ModelCapability(provider: .agy, model: choice.model, name: name, efforts: [choice.effort], defaultEffort: choice.effort, isDefault: false))
            }
        }
        guard !rows.isEmpty else { throw YmuxError.message("Antigravity returned no available models. Check agy models in a terminal. If signed out, run agy login there, then refresh capabilities.") }
        return rows
    }

    static func load(executable: String, environment: [String: String], forceRefresh: Bool = false) throws -> [ModelCapability] {
        if !forceRefresh {
            cacheLock.lock()
            let cached = cache[executable]
            cacheLock.unlock()
            if let cached, Date().timeIntervalSince(cached.loadedAt) < cacheTTL {
                return cached.models
            }
        }
        let version = try PiCatalog.query(executable: executable, arguments: ["--version"], environment: environment, cli: "agy")
        let fields = version.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        let parts = fields.compactMap { UInt($0) }
        guard fields.count == 3, parts.count == 3, (parts[0], parts[1], parts[2]) >= (1, 6, 4) else {
            throw YmuxError.message("Antigravity requires agy 1.6.4 or newer. Update agy or check its path in Settings → Advanced.")
        }
        let models = try parse(PiCatalog.query(executable: executable, arguments: ["models"], environment: environment, cli: "agy"))
        cacheLock.lock()
        cache[executable] = (Date(), models)
        cacheLock.unlock()
        return models
    }
}

extension Coordinator {
    public var agyExecutable: String { Settings.toolPath(state.settings.agyExecutable ?? AgyCatalog.executable) }
    func validateAgySession(readOnly _: Bool = false) throws {
        if let problem = providerProblem(.agy) { throw YmuxError.message(problem) }
    }
}

extension Goal {
    var usesAgy: Bool { ownerModelChoice?.provider == .agy || ownerReplacementModelChoice?.provider == .agy }
}

extension Session {
    var hasAgyHistory: Bool { provider == .agy || conversationHistory?.contains { $0.provider == .agy } == true }
}
