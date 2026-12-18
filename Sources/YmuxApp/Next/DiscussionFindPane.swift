import SwiftUI
import YmuxCore

enum DiscussionFindOperation { case open, next, previous }

extension Notification.Name {
    /// Posted by the Find menu items when no terminal or review file editor takes them.
    static let discussionFind = Notification.Name("ymuxDiscussionFind")
}

/// The search controls for a saved conversation. The page renders the current matching
/// message when it would otherwise be hidden. It keeps that message visible after Done.
struct DiscussionFindPane<Content: View>: View {
    let identity: String
    let entries: [GoalLedgerEntry]
    @Binding var focus: String?
    /// A search to start with, at the message it names (#479).
    var opening: LedgerFind? = nil
    @ViewBuilder let content: (LedgerFind?, @escaping (Int) -> Void) -> Content

    private struct Search {
        var request: LedgerFind?
        var matches: [String] = []
        var position = -1
        var searching = false
    }

    @Environment(\.workspaceWindow) private var workspace
    @FocusState private var findFocused: Bool
    @State private var searches = GoalScoped(Search())
    @State private var searchTask: Task<Void, Never>?

    private var search: Search {
        get { searches.value(for: identity) }
        nonmutating set { searches.set(newValue, for: identity) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if search.request != nil { findBar }
            content(search.request, moveToMessage)
        }
        .onReceive(NotificationCenter.default.publisher(for: .discussionFind)) { note in
            guard workspace.receivesRequests, let operation = note.object as? DiscussionFindOperation else { return }
            switch operation {
            case .open:
                if search.request == nil { search.request = LedgerFind() }
                findFocused = true
            case .next: step(1)
            case .previous: step(-1)
            }
        }
        .onChange(of: identity) { _, _ in close() }
        .onChange(of: entries) { _, _ in
            if search.request != nil { searchEntries(keepingCurrent: true) }
        }
        .onAppear {
            guard let opening, search.request == nil else { return }
            search = Search(request: opening)
            searchEntries(keepingCurrent: false, startingAt: opening.entryID)
        }
        .onDisappear { searchTask?.cancel() }
    }

    private var findBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in discussion", text: Binding(get: { search.request?.query ?? "" }, set: setQuery))
                .textFieldStyle(.plain).focused($findFocused)
                .onKeyPress(.return, phases: .down) { step($0.modifiers.contains(.shift) ? -1 : 1); return .handled }
                .onExitCommand(perform: close)
            if !(search.request?.query ?? "").isEmpty {
                Text(search.matches.isEmpty ? (search.searching ? "Searching…" : "No matches") :
                        "\(search.position + 1) of \(search.matches.count) \(search.matches.count == 1 ? "message" : "messages")")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            Button { step(-1) } label: { Image(systemName: "chevron.up") }.help("Previous match (⇧⌘G)").disabled(search.matches.isEmpty)
            Button { step(1) } label: { Image(systemName: "chevron.down") }.help("Next match (⌘G)").disabled(search.matches.isEmpty)
            Button("Done", action: close).help("Close search (Escape)")
        }
        .buttonStyle(.borderless).padding(.horizontal, 16).padding(.vertical, 6)
        .background(.bar).overlay(alignment: .bottom) { Divider() }
    }

    private func close() {
        searchTask?.cancel()
        searchTask = nil
        search = Search()
        findFocused = false
    }

    private func setQuery(_ query: String) {
        guard let request = search.request, request.query != query else { return }
        search = Search(request: LedgerFind(query: query))
        searchEntries(keepingCurrent: false, after: .milliseconds(120))
    }

    private func step(_ offset: Int) {
        var result = search
        guard !result.matches.isEmpty else { return }
        result.request?.step = offset
        result.request?.request += 1
        search = result
    }

    /// Starts at the newest matching message, or `startingAt`. Refreshing after an edit or append keeps
    /// the current message if it still matches.
    private func searchEntries(keepingCurrent: Bool, startingAt entryID: String? = nil, after delay: Duration = .zero) {
        searchTask?.cancel()
        guard let query = search.request?.query, !query.isEmpty else { return }
        search.searching = true
        searchTask = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            let scan = Task.detached(priority: .userInitiated) {
                DiscussionSearch.matches(entries, query: query, isCancelled: { Task.isCancelled })
            }
            let matches = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard !Task.isCancelled, searches.goalID == identity, search.request?.query == query else { return }
            var result = search
            result.searching = false
            result.matches = matches
            if keepingCurrent, let current = result.request?.entryID, let position = matches.firstIndex(of: current) {
                result.position = position
                search = result
            } else {
                showMatch(entryID.flatMap { matches.firstIndex(of: $0) } ?? matches.count - 1, in: &result, arrivesAtEnd: false)
            }
        }
    }

    /// WebKit reaches the end of the occurrences inside one message.
    private func moveToMessage(_ offset: Int) {
        var result = search
        let count = result.matches.count
        guard count > 0 else { return }
        showMatch((result.position + offset + count) % count, in: &result, arrivesAtEnd: offset < 0)
    }

    private func showMatch(_ position: Int, in result: inout Search, arrivesAtEnd: Bool) {
        let entry = result.matches.indices.contains(position) ? result.matches[position] : nil
        result.position = position
        result.request?.entryID = entry
        result.request?.arrivesAtEnd = arrivesAtEnd
        result.request?.step = 0
        result.request?.request += 1
        if let entry { focus = entry }
        search = result
    }
}
