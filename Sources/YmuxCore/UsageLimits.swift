import Foundation
import YmuxProtocol
#if canImport(Combine)
import Combine
#endif

/// Stable identity across polls and reconnects. Only the Mac stores a selection.
package struct UsageToolbarSelection: Codable, Equatable, Hashable, Sendable {
    package let hostID: String?
    package let provider: String
    package let group: String?
    package let label: String

    package init(hostID: String? = nil, provider: String, group: String? = nil, label: String) {
        self.hostID = hostID
        self.provider = provider
        self.group = group
        self.label = label
    }

    package var stored: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    package static func read(_ stored: String?) -> Self? {
        guard let stored, !stored.isEmpty,
              let value = try? JSONDecoder().decode(Self.self, from: Data(stored.utf8)),
              UsageMonitor.providers.contains(where: { $0.rawValue == value.provider }),
              [value.hostID, value.group, value.label].compactMap({ $0 }).allSatisfy({
                  !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { return nil }
        return value
    }

    package func window(in provider: HostAPI.UsageLimits.Provider) -> HostAPI.UsageLimits.Window? {
        guard provider.id == self.provider else { return nil }
        return provider.windows.first { $0.group == group && $0.label == label }
    }
}

/// Host-local, in memory. A failure changes the error, never the last successful sample.
struct UsageMonitor {
    static let providers: [AgentProvider] = [.codex, .claude, .agy]
    static let interval: TimeInterval = 15 * 60

    struct Schedule {
        var failures = 0
        var next = Date.distantPast
        var manual = Date.distantPast

        mutating func finish(_ provider: AgentProvider, success: Bool, at now: Date) {
            failures = success ? 0 : min(failures + 1, 5)
            let delay = provider == .claude && !success ? Self.backoff(failures) : UsageMonitor.interval
            next = now.addingTimeInterval(delay)
            if provider == .claude { manual = success ? now.addingTimeInterval(60) : next }
        }

        static func backoff(_ failures: Int) -> TimeInterval {
            UsageMonitor.interval * pow(2, Double(failures - 1))
        }
    }

    var limits = HostAPI.UsageLimits(providers: providers.map { .init(id: $0.rawValue, name: $0.title) })
    var schedules: [AgentProvider: Schedule] = [:]
    var waitingForCodex = false

    func due(_ provider: AgentProvider, manual: Bool, now: Date) -> Bool {
        guard limits.providers.first(where: { $0.id == provider.rawValue })?.refreshing != true else { return false }
        let schedule = schedules[provider] ?? Schedule()
        return now >= (manual ? schedule.manual : schedule.next)
    }

    mutating func finish(_ provider: AgentProvider, result: Result<[HostAPI.UsageLimits.Window], Error>, now: Date) {
        guard let index = limits.providers.firstIndex(where: { $0.id == provider.rawValue }) else { return }
        var row = limits.providers[index]
        row.refreshing = false
        switch result {
        case .success(let windows):
            row.error = nil
            row.windows = windows
            row.updatedAt = now
        case .failure(let error):
            // Never pass raw CLI output or server errors through to clients or agents.
            row.error = (error as? YmuxError)?.localizedDescription ?? "Could not read usage."
        }
        limits.providers[index] = row
        schedules[provider, default: Schedule()].finish(provider, success: row.error == nil, at: now)
    }
}

extension Coordinator {
    public var usageLimits: HostAPI.UsageLimits? {
        state.settings.showUsageLimits == true ? usageCache.limits : nil
    }

    #if canImport(Combine)
    /// Sidebar observers need no session or token-stream updates.
    package var usageChanges: AnyPublisher<HostAPI.UsageLimits?, Never> {
        $state.map { $0.settings.showUsageLimits == true }.removeDuplicates()
            .combineLatest($usageCache.map(\.limits)) { enabled, limits in enabled ? limits : nil }
            .removeDuplicates().eraseToAnyPublisher()
    }
    #endif

    public func setUsageLimits(_ enabled: Bool) {
        guard enabled != (state.settings.showUsageLimits == true) else { return }
        state.settings.showUsageLimits = enabled
        saveUI()
        if enabled { refreshUsageLimits() }
    }

    public func refreshUsageLimits() { pollUsageLimits(manual: true) }

    /// The maintenance loop does no work on another provider's behalf and never
    /// waits for a probe. In-flight jobs finish gracefully even if switched off.
    func pollUsageLimits(manual: Bool = false, now: Date = Date()) {
        guard state.settings.showUsageLimits == true else { return }
        for (index, provider) in UsageMonitor.providers.enumerated() {
            let reconnected = provider == .codex && client.connected && usageCache.waitingForCodex
            guard usageCache.due(provider, manual: manual || reconnected, now: now) else { continue }
            if provider == .codex { usageCache.waitingForCodex = !client.connected && usageProbeOverride == nil }
            usageCache.limits.providers[index].refreshing = true
            Task { [weak self] in
                guard let self else { return }
                guard self.usageLimits != nil else { self.usageCache.limits.providers[index].refreshing = false; return }
                do {
                    let windows = try await self.readUsage(provider)
                    guard !windows.isEmpty else { throw YmuxError.message("No usage windows reported.") }
                    self.usageCache.finish(provider, result: .success(windows), now: Date())
                } catch {
                    self.usageCache.finish(provider, result: .failure(error), now: Date())
                }
            }
        }
    }

    private func readUsage(_ provider: AgentProvider) async throws -> [HostAPI.UsageLimits.Window] {
        if let probe = usageProbeOverride { return try await probe(provider) }
        if provider == .codex {
            guard client.connected else { throw YmuxError.message("Codex is disconnected.") }
            let response: Object
            do { response = try await client.call("account/rateLimits/read", timeout: 15) }
            catch { throw YmuxError.message("Codex could not report limits. Check the connection and sign-in.") }
            return await Task.detached(priority: .utility) { UsageParser.codex(response) }.value
        }
        let claude = state.settings.claudeExecutable, agy = state.settings.agyExecutable, directory = self.directory
        return try await Task.detached(priority: .utility) {
            switch provider {
            case .agy: return try UsageProbe.agy(Settings.toolPath(agy ?? AgyCatalog.executable))
            case .claude: return try await UsageProbe.claude(Settings.toolPath(claude ?? ClaudeCatalog.defaultExecutable), directory: directory.appendingPathComponent("usage-probe"))
            default: return []
            }
        }.value
    }
}

extension HostAPI.UsageLimits {
    var agentFields: Object { agentFields(includeErrorDetails: true) }

    /// The manager settings view aggregates snapshots from other hosts. Report
    /// failure without forwarding any free-form diagnostic from those hosts.
    func agentFields(includeErrorDetails: Bool) -> Object {
        let iso = HostISO8601()
        var fields: Object = [:]
        for provider in providers {
            var item: Object = ["windows": provider.windows.map { window -> Object in
                var result: Object = ["label": window.label, "remaining_percent": window.remainingPercent]
                result["group"] = window.group
                result["resets_at"] = window.resetsAt.map(iso.string)
                return result
            }]
            item["updated_at"] = provider.updatedAt.map(iso.string)
            item["error"] = provider.error.map { includeErrorDetails ? $0 : "Usage unavailable" }
            if provider.refreshing { item["refreshing"] = true }
            fields[provider.id] = item
        }
        return fields
    }
}
