import Foundation

/// The agents' instructions and guides (#507). Each case is one Markdown file in `prompts/`, which
/// is what ymux sends: SwiftPM compiles the files into the binary (`.embedInCode` in Package.swift),
/// so no build needs a resource bundle or this checkout at run time. `prompts/README.md` says which
/// session gets which file, and has the markers' syntax.
public enum Prompt: String, CaseIterable, Sendable {
    case goalManager = "sessions/goal-manager", subordinateManager = "sessions/subordinate-manager"
    case goalLead = "sessions/goal-lead", worker = "sessions/worker"
    case quickChat = "sessions/quick-chat", sideChat = "sessions/side-chat"

    case inlineAppsGuide = "guides/inline-apps", pullRequestGuide = "guides/pr-review", reviewCommentsGuide = "guides/review-comments"
    case backgroundGoalsGuide = "guides/background-goals", goalRoutingGuide = "guides/goal-routing", reviewWritingGuide = "guides/review-writing"

    case linuxServer = "notes/linux-server", pi = "notes/pi", agy = "notes/agy", olderCodexRouting = "notes/older-codex-routing"

    case goalReview = "shared/goal-review", goalCompletion = "shared/goal-completion", goalLink = "shared/goal-link"
    case inlineAppsPointer = "shared/inline-apps-pointer", sessionEnd = "shared/session-end"
    case managerGoals = "shared/manager-goals", managerWorkers = "shared/manager-workers"
    case routingRules = "shared/routing-rules", leadRouting = "shared/lead-routing"

    private var bytes: [UInt8] {
        switch self {
        case .goalManager: PackageResources.goal_manager_md
        case .subordinateManager: PackageResources.subordinate_manager_md
        case .goalLead: PackageResources.goal_lead_md
        case .worker: PackageResources.worker_md
        case .quickChat: PackageResources.quick_chat_md
        case .sideChat: PackageResources.side_chat_md
        case .inlineAppsGuide: PackageResources.inline_apps_md
        case .pullRequestGuide: PackageResources.pr_review_md
        case .reviewCommentsGuide: PackageResources.review_comments_md
        case .backgroundGoalsGuide: PackageResources.background_goals_md
        case .goalRoutingGuide: PackageResources.goal_routing_md
        case .reviewWritingGuide: PackageResources.review_writing_md
        case .linuxServer: PackageResources.linux_server_md
        case .pi: PackageResources.pi_md
        case .agy: PackageResources.agy_md
        case .olderCodexRouting: PackageResources.older_codex_routing_md
        case .goalReview: PackageResources.goal_review_md
        case .goalCompletion: PackageResources.goal_completion_md
        case .goalLink: PackageResources.goal_link_md
        case .inlineAppsPointer: PackageResources.inline_apps_pointer_md
        case .sessionEnd: PackageResources.session_end_md
        case .managerGoals: PackageResources.manager_goals_md
        case .managerWorkers: PackageResources.manager_workers_md
        case .routingRules: PackageResources.routing_rules_md
        case .leadRouting: PackageResources.lead_routing_md
        }
    }
    /// The file as it is in the repository.
    public var source: String { String(decoding: bytes, as: UTF8.self) }

    private static let templates: [Prompt: Result<PromptTemplate, PromptTemplate.Mistake>] =
        Dictionary(uniqueKeysWithValues: allCases.map { prompt in (prompt, Result { () throws(PromptTemplate.Mistake) in try PromptTemplate(prompt.source) }) })
    /// The parsed file. Throws for a mistake in its markers, which the tests check in every file.
    public func template() throws -> PromptTemplate { try Self.templates[self]!.get() }

    /// The text ymux sends: the file with its placeholders filled in and its conditions decided.
    public func text(_ values: [String: PromptValue] = [:]) -> String {
        do { return try template().text(values) { name in try Prompt(rawValue: name)?.template() } } catch {
            // Not reached: the tests render every file. Agents then still get the text around it.
            assertionFailure("prompts/\(rawValue).md: \(error)")
            return source
        }
    }
}

/// What a placeholder or a condition stands for: text, or on and off for a condition only.
public enum PromptValue: Equatable, Sendable, ExpressibleByStringInterpolation, ExpressibleByBooleanLiteral {
    case text(String), flag(Bool)
    public init(stringLiteral value: String) { self = .text(value) }
    public init(booleanLiteral value: Bool) { self = .flag(value) }
    /// `{% if name %}`: on, or a text that isn't empty.
    var isOn: Bool { switch self { case .text(let text): !text.isEmpty; case .flag(let on): on } }
}
