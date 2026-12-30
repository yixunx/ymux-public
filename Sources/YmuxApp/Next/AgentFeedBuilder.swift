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
        let markdown: [String: [FeedMarkdown.Segment]]

        init(key: Key, result: FeedBuildResult, markdown: [String: [FeedMarkdown.Segment]]) {
            self.key = key
            self.result = result
            self.markdown = markdown
        }
    }

    private let cache = FeedPresentationCache()
    private var last: Snapshot?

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
        for turn in result.turns {
            for case let .assistant(_, text, _) in turn.blocks {
                try Task.checkCancellation()
                markdown[text] = last?.markdown[text] ?? FeedMarkdown.parse(text)
            }
        }
        try Task.checkCancellation()
        let snapshot = Snapshot(key: key, result: result, markdown: markdown)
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

    func request(for key: String, build: @escaping Build) {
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
                    // as the discussion flip. Give that frame a chance to commit.
                    try? await Task.sleep(for: .milliseconds(12))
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
