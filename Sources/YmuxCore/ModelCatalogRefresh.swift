import Foundation
import YmuxProtocol

/// A named result for each configured host, including hosts that could not refresh.
public struct HostModelRefreshResult: Identifiable, Equatable, Sendable {
    public enum Outcome: Equatable, Sendable { case refreshed, skipped, failed }
    public let id: String
    public let outcome: Outcome
    public let message: String
}

extension RemoteHost {
    /// Discovery only: never installs a binary, runs an update hook, or reconnects.
    public func refreshModels() async -> HostModelRefreshResult {
        func result(_ outcome: HostModelRefreshResult.Outcome, _ message: String) -> HostModelRefreshResult {
            HostModelRefreshResult(id: config.id, outcome: outcome, message: config.name + ": " + message)
        }
        guard link == .connected else { return result(.skipped, "Models not refreshed; host is offline.") }
        guard hello?.supports(.modelsRefresh) == true else {
            return result(.skipped, "Models not refreshed; update ymuxd to support model refresh.")
        }
        do {
            // HostClient bounds discovery to 180 seconds and then pulls the workspace.
            let warnings = try await client.refreshModelCapabilities()
            if !warnings.isEmpty { return result(.failed, "Models refreshed with problems: " + warnings.joined(separator: "; ")) }
            return result(.refreshed, "Models refreshed.")
        } catch HostClient.ClientError.timedOut {
            return result(.failed, "Model refresh timed out.")
        } catch HostClient.ClientError.disconnected {
            return result(.failed, "Model refresh failed; host disconnected.")
        } catch {
            return result(.failed, "Model refresh failed: " + error.localizedDescription)
        }
    }
}

extension Coordinator {
    /// Settings → Models: finish this Mac first, then discover on every host in parallel.
    /// A host's failure is a result, so it cannot cancel another host's discovery.
    public func refreshModelCapabilities() async -> [HostModelRefreshResult] {
        // This Mac's problems, model settings that name a model it lost among them (#503), are listed too.
        // Settings problems Settings → Models already lists stay out of the results.
        let shown = Set(view.modelSettingProblems)
        let problems = await refreshModelCatalogReportingFailures().filter { !shown.contains($0) }
        let local = problems.isEmpty ? [] : [HostModelRefreshResult(id: "local", outcome: .failed, message: "This Mac: " + problems.joined(separator: " "))]
        let hosts = remoteHosts?() ?? []
        return await withTaskGroup(of: (Int, HostModelRefreshResult).self) { group in
            for (index, host) in hosts.enumerated() {
                group.addTask { (index, await host.refreshModels()) }
            }
            var results: [(Int, HostModelRefreshResult)] = []
            for await result in group { results.append(result) }
            return local + results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}
