import XCTest
@testable import YmuxCore

final class ModelChoicesCacheTests: XCTestCase {
    private var catalog: [ModelCapability] {
        AgentProvider.allCases.map { ModelCapability(provider: $0, model: "model-\($0.rawValue)", name: $0.title, efforts: ["low", "high"], defaultEffort: "high", isDefault: false) }
    }
    private func previousResult(_ settings: Settings) -> [ModelChoice] {
        var choices = (settings.modelCatalog ?? []).flatMap(\.choices)
        if let disabled = settings.clientModels?.disabled { choices.removeAll { disabled.contains($0) } }
        guard let allowed = settings.allowedModels else { return choices.filter { $0.provider != .pi && $0.provider != .agy } }
        return choices.filter { allowed.contains($0) }
    }

    func testCachedChoicesMatchPreviousFilteringIncludingOrderAndDuplicates() {
        let choices = catalog.flatMap(\.choices)
        let unknown = ModelChoice(provider: .pi, model: "missing", effort: "high")
        let allowlists: [[ModelChoice]?] = [nil, [], choices, [choices[5], choices[0], choices[0], unknown]]
        for allowed in allowlists {
            for disabled in [[], [choices[0], choices[2], choices[5], unknown]] {
                var snapshot = Snapshot()
                snapshot.settings.modelCatalog = catalog + [catalog[0]]
                snapshot.settings.allowedModels = allowed
                snapshot.settings.clientModels = ClientModelSettings(disabled: disabled, defaultModel: nil)
                let view = WorkspaceView(state: WorkspaceView.State(snapshot))
                XCTAssertEqual(view.availableModelChoices, previousResult(snapshot.settings))
                XCTAssertEqual(view.availableModelChoices, previousResult(snapshot.settings), "cache hit keeps catalog ordering and duplicates")
            }
        }
    }

    func testModelChoicesComputeOnlyOncePerCacheIncludingAnEmptyResult() {
        let allowlists: [[ModelChoice]?] = [nil, []]
        for allowed in allowlists {
            let cache = StateCaches()
            var settings = Settings(), reads = 0
            settings.modelCatalog = catalog
            settings.allowedModels = allowed
            func input() -> Settings { reads += 1; return settings }
            for _ in 0..<100 { XCTAssertEqual(cache.availableModelChoices(settings: input()), previousResult(settings)) }
            XCTAssertEqual(reads, 1, "even an empty result is cached without re-reading the settings")
        }
    }

    @MainActor func testStateChangesInvalidateModelsAndLiveStatusSharesTheCache() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let c = try Coordinator(directory: directory)
        c.state.settings.modelCatalog = catalog
        let first = c.view, original = first.availableModelChoices
        c.busy = true
        XCTAssertTrue(first.caches === c.view.caches)
        XCTAssertEqual(c.availableModelChoices, original)
        let selected = catalog[2].choices[1]
        c.state.settings.allowedModels = [selected]
        XCTAssertFalse(first.caches === c.view.caches)
        XCTAssertEqual(c.availableModelChoices, [selected])
        XCTAssertEqual(first.availableModelChoices, original, "old views keep their own state version")
        c.state.settings.modelCatalog?.removeAll { $0.provider == .pi }
        XCTAssertEqual(c.availableModelChoices, [])
        c.state.settings.modelCatalog?.append(catalog[2])
        XCTAssertEqual(c.availableModelChoices, [selected])
        c.state.settings.clientModels = ClientModelSettings(disabled: [selected], defaultModel: selected)
        XCTAssertEqual(c.availableModelChoices, [])
        c.state.settings.clientModels = nil
        XCTAssertEqual(c.availableModelChoices, [selected])
        c.state.settings.allowedModels = nil
        XCTAssertEqual(c.availableModelChoices, original, "nil allowlist again leaves pi off")
    }

    func testDifferentHostsAndRemoteWireChoicesStayIndependent() {
        var snapshot = Snapshot()
        snapshot.settings.modelCatalog = catalog
        let local = WorkspaceView(state: WorkspaceView.State(snapshot))
        let original = local.availableModelChoices
        let remote = WorkspaceView(state: WorkspaceView.State(snapshot))
        remote.storage.modelChoices = [catalog[2].choices[1]]
        XCTAssertEqual(remote.availableModelChoices, [catalog[2].choices[1]], "a remote host's advertised choices override this Mac's catalog and allowlist")
        let nextRemote = WorkspaceView(state: WorkspaceView.State(snapshot))
        nextRemote.storage.modelChoices = []
        XCTAssertEqual(nextRemote.availableModelChoices, [], "an empty remote catalog cannot fall back to the local cache")
        XCTAssertEqual(local.availableModelChoices, original)
        XCTAssertEqual(remote.availableModelChoices, [catalog[2].choices[1]], "an older remote view keeps its own advertised list")
    }
}
