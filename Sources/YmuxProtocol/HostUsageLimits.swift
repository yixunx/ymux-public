import Foundation

extension HostAPI {
    /// Present only while this host has opted in. Groups distinguish model families
    /// that draw on separate allowances within one provider.
    public struct UsageLimits: Codable, Equatable, Sendable {
        public struct Window: Codable, Equatable, Sendable {
            public var group: String?
            public var label: String
            public var remainingPercent: Int
            public var resetsAt: Date?

            public init(group: String? = nil, label: String, remainingPercent: Int, resetsAt: Date? = nil) {
                self.group = group
                self.label = label
                self.remainingPercent = remainingPercent
                self.resetsAt = resetsAt
            }
        }

        public struct Provider: Codable, Equatable, Sendable, Identifiable {
            public var id: String
            public var name: String
            public var windows: [Window] = []
            /// Date of the last success, even after a later error.
            public var updatedAt: Date?
            public var error: String?
            public var refreshing = false

            public init(id: String, name: String) {
                self.id = id
                self.name = name
            }
        }

        public var providers: [Provider]
        public init(providers: [Provider]) { self.providers = providers }

        public var minimum: Int? { providers.flatMap(\.windows).map(\.remainingPercent).min() }
        public var refreshing: Bool { providers.contains(where: \.refreshing) }
        public var hasError: Bool { providers.contains { $0.error != nil } }
    }

    public struct UsageSetting: Codable, Sendable {
        public var enabled: Bool
        public init(enabled: Bool) { self.enabled = enabled }
    }
}
