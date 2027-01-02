import Foundation
import SwiftUI
import YmuxCore
import YmuxProtocol

/// One per cached session. The mutable row/diff cache never leaves its actor.
/// Only value snapshots cross from the UI, including the full-output flags
/// (the host and the action router must stay on the main actor).
actor AgentFeedBuilder {
    typealias Key = AgentFeedSessionStore.BuildCacheKey

    final class Snapshot: Sendable {
        let key: Key
        let result: FeedBuildResult
        let stamps: [String: FeedStamp]
        let prompts: [String: FeedMarkdown.Prompt]
        let markdown: [String: [FeedMarkdown.Segment]]

        init(key: Key, result: FeedBuildResult, stamps: [String: FeedStamp] = [:], prompts: [String: FeedMarkdown.Prompt] = [:], markdown: [String: [FeedMarkdown.Segment]]) {
            self.key = key
            self.result = result
            self.stamps = stamps
            self.prompts = prompts
            self.markdown = markdown
        }
    }

    private let cache = FeedPresentationCache()
    private var last: Snapshot?
    private var formatter: FeedStampFormatter?

    func build(key: Key, items: [AgentFeedItem], directories: [URL], fullOutputs: [String: String]) throws -> Snapshot {
        try Task.checkCancellation()
        if let last, last.key == key { return last }
        let filtering = !key.filterQuery.isEmpty
        let options = FeedPresentation.Options(
            isActiveTurn: key.isActiveTurn,
            isRemote: key.isRemote,
            canOpenRemoteInVSCode: key.canOpenRemoteInVSCode,
            filterQuery: key.filterQuery,
            attachmentDirectories: directories,
            homeDirectory: NSHomeDirectory(),
            maxTailTurns: filtering ? nil : key.visibleTurns,
            maxTailBlocks: filtering ? nil : key.maxBlocks,
            hasCompleteFullOutput: { item in
                guard let text = fullOutputs[item.id], !text.isEmpty else { return false }
                return item.outputTotalChars.map { text.count >= $0 } ?? true
            }
        )
        let result = FeedPresentation.build(items: items, options: options, cache: cache)
        // Keep only the current window's parsed prose. TextKit and themed
        // attributed strings still belong to the main actor.
        var markdown: [String: [FeedMarkdown.Segment]] = [:]
        var prompts: [String: FeedMarkdown.Prompt] = [:]
        for turn in result.turns {
            for block in turn.blocks {
                try Task.checkCancellation()
                switch block {
                case .assistant(_, let text, _):
                    markdown[text] = last?.markdown[text] ?? FeedMarkdown.parse(text)
                case .user(_, _, let presentation):
                    let text = presentation.cleanedText
                    prompts[text] = last?.prompts[text] ?? FeedMarkdown.Prompt(text)
                default: break
                }
            }
        }
        try Task.checkCancellation()
        if last?.key.locale != key.locale || last?.key.timeZone != key.timeZone {
            formatter = FeedStampFormatter(locale: key.locale, timeZone: key.timeZone)
        }
        let stamps = formatter?.stamps(for: result.turns, today: key.today) ?? [:]
        let snapshot = Snapshot(key: key, result: result, stamps: stamps, prompts: prompts, markdown: markdown)
        last = snapshot
        return snapshot
    }
}

/// One render lane per inspector. During streaming, finish the current revision
/// and keep only the newest pending snapshot so a fast producer can't starve
/// the UI. A session change cancels both, even for A → B → A.
@MainActor final class AgentFeedRenderer: ObservableObject {
    typealias Build = @Sendable () async throws -> AgentFeedBuilder.Snapshot

    @Published private var displayed: AgentFeedBuilder.Snapshot?
    private var session: String?
    private var pending: Build?
    private var task: Task<Void, Never>?
    private var generation = 0

    func snapshot(for key: String) -> AgentFeedBuilder.Snapshot? {
        session == key ? displayed : nil
    }

    func cancel() {
        task?.cancel()
        generation += 1
        task = nil
        pending = nil
        session = nil
        if displayed != nil { displayed = nil }
    }

    func request(for key: String, requestedAt: ContinuousClock.Instant = .now,
                 discussion: DiscussionHandle? = nil, build: @escaping Build) {
        if session != key {
            cancel()
            session = key
        }
        pending = build
        guard task == nil else { return }
        let token = generation
        task = Task { [weak self] in
            while let self, self.generation == token, let next = self.pending {
                self.pending = nil
                let snapshot = try? await next()
                guard !Task.isCancelled, self.generation == token else { return }
                if self.displayed == nil {
                    // A cache hit can return during the same SwiftUI transaction
                    // as the discussion flip. Allow the first frame 12ms from
                    // selection, including the time spent preparing that frame.
                    let deadline = requestedAt.advanced(by: .milliseconds(12))
                    if deadline > .now { try? await Task.sleep(until: deadline, clock: .continuous) }
                    // A resized discussion needs a WebKit presentation after layout.
                    // Give its reveal priority over mounting even a cached feed.
                    await discussion?.waitForReveal()
                }
                guard !Task.isCancelled, self.generation == token else { return }
                if let snapshot { self.displayed = snapshot }
                if self.pending == nil {
                    self.task = nil
                    return
                }
            }
        }
    }
}
