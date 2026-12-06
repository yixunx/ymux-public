import Foundation

/// The remote hosts' connection at a glance, for the sidebar's Remote hosts button (#290):
/// one state for all of them, its symbol and the sentence the tooltip and VoiceOver read.
/// Any host offline wins over one connecting, and connecting over connected, because the
/// button points at what may need you. With no hosts there's nothing to summarize and the
/// app shows no button.
public struct RemoteHostsSummary: Equatable, Sendable {
    public enum State: Equatable, Sendable { case connected, connecting, someOffline, allOffline }
    public struct Host: Equatable, Sendable {
        public var name: String
        public var reachability: RemoteHost.Reachability
        public init(name: String, reachability: RemoteHost.Reachability) { self.name = name; self.reachability = reachability }
    }

    /// nil with no hosts.
    public let state: State?
    public let names: [String]
    public let offline: [String]
    public let connecting: [String]

    public init(_ hosts: [Host]) {
        names = hosts.map(\.name)
        offline = hosts.filter { $0.reachability == .offline }.map(\.name)
        connecting = hosts.filter { $0.reachability == .connecting }.map(\.name)
        state = hosts.isEmpty ? nil
            : offline.count == hosts.count ? .allOffline
            : !offline.isEmpty ? .someOffline
            : !connecting.isEmpty ? .connecting
            : .connected
    }

    /// Whether the state asks for a look: a host is offline, so its goals show the last copy
    /// this Mac saved and replies wait to send.
    public var needsAttention: Bool { state == .someOffline || state == .allOffline }

    /// The SF Symbol: a cloud, like the mark on a remote goal's icon, that changes shape as
    /// well as color, so the state reads without color too.
    public var symbol: String {
        switch state {
        case .connected, nil: return "icloud"
        case .connecting: return "arrow.clockwise.icloud"
        case .someOffline: return "exclamationmark.icloud"
        case .allOffline: return "icloud.slash"
        }
    }

    /// "Work Coder is connected", "All 3 hosts are connected", "Connecting to GPU Box",
    /// "Home Linux is offline", "2 of 3 hosts are offline"; empty with no hosts.
    public var description: String {
        let total = names.count
        switch state {
        case nil: return ""
        case .connected: return total == 1 ? "\(names[0]) is connected" : "All \(total) hosts are connected"
        case .connecting: return connecting.count == 1 ? "Connecting to \(connecting[0])" : "Connecting to \(connecting.count) hosts"
        case .someOffline: return offline.count == 1 ? "\(offline[0]) is offline" : "\(offline.count) of \(total) hosts are offline"
        case .allOffline: return total == 1 ? "\(offline[0]) is offline" : "All \(total) hosts are offline"
        }
    }
}
