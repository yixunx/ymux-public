import Combine
import Observation
import SwiftUI
import WebKit
import YmuxCore
import YmuxProtocol

/// What goal links and bare goal IDs are looked up in (#478): this Mac's goals and every remote
/// host's. `revision` changes when a host is added, removed, or goes on or off line, which the
/// hosts' views don't tell.
@MainActor final class GoalMentionHosts: ObservableObject {
    static let shared = GoalMentionHosts()
    @Published private(set) var revision = 0
    private var hosts: AnyCancellable?
    private var links: [AnyCancellable] = []
    private init() {
        hosts = RemoteHosts.shared.$hosts.sink { [weak self] hosts in
            guard let self else { return }
            links = hosts.map { host in
                host.status.$value.map { $0.reachability == .offline }.removeDuplicates().dropFirst().sink { [weak self] _ in self?.changed() }
            }
            changed()
        }
    }
    /// After the change that's being published.
    private func changed() { DispatchQueue.main.async { self.revision += 1 } }

    /// In the order the window looks for a goal: this Mac, then the hosts as in Settings.
    var sources: [GoalMentions.Source] {
        guard let local = RemoteHosts.shared.localModel else { return [] }
        return [.init(hostID: nil, name: "This Mac", view: local.view)]
            + RemoteHosts.shared.hosts.map { .init(hostID: $0.config.id, name: $0.config.name, view: $0.view, offline: $0.status.value.reachability == .offline) }
    }
    func resolve(_ references: [String], on model: (any WorkspaceHost)?) -> [String: GoalMention] {
        GoalMentions.resolve(references, page: (model as? RemoteHost)?.config.id, sources: sources)
    }
    /// Opens a goal link's goal, on whichever host has it. The link's ID may be shortened.
    func open(_ target: GoalReference.Target) {
        let id = resolve([target.id], on: nil)[target.id]?.goalID ?? target.id
        NotificationCenter.default.post(name: .openGoalOnAnyHost, object: id, userInfo: target.entryID.map { ["entry": $0] })
    }
    /// Text shown as written, not as Markdown, with each goal link in it as the goal's title.
    func titles(in text: String, on model: (any WorkspaceHost)?) -> String {
        GoalReference.plainLinks(text) { self.resolve([$0], on: model)[$0]?.plain }
    }
    /// A line of Markdown as plain words, each goal it mentions by its title: for a menu, a
    /// tooltip or a one-line preview.
    func plain(_ markdown: String, on model: (any WorkspaceHost)?) -> String {
        var text = LedgerMarkdown.attributedInline(markdown)
        let spans = text.goalMentions
        guard !spans.isEmpty else { return String(text.characters) }
        let mentions = resolve(spans.map(\.id), on: model)
        for span in spans.reversed() {
            if let mention = mentions[span.id] { text.characters.replaceSubrange(span.range, with: GoalReference.label(mention.plain, entryID: span.entryID)) }
        }
        return String(text.characters)
    }
}

/// Keeps one web page's goal links and bare goal IDs showing their goals (`GoalMentionHTML`).
/// The page's HTML has placeholders; `fill` completes what is sent to it, and a goal's new title
/// or status then edits its chips in the page. Nothing else of the page is rendered again.
@MainActor final class GoalMentionPage {
    private var references: [String] = [], model: (any WorkspaceHost)?
    private var shown: [String: GoalMention] = [:], missing: String?
    private weak var view: WKWebView?
    private var hosts: AnyCancellable?
    /// Counts changes of what's followed, so an observation of an earlier page is ignored.
    private var generation = 0
    private var following = false
    /// There are goals to look in; before the app has its data, text stays as written.
    private var ready = false
    private var scheduled = false
    /// The page was loading or being patched when its goals changed.
    private var pending = false
    /// Whether the page can't take a script now; it calls `settled()` later.
    var busy: () -> Bool = { false }

    /// The page shows `html` (with placeholders) from now on; call before `fill`.
    func show(_ html: String, on model: (any WorkspaceHost)?, in view: WKWebView) {
        self.view = view
        let next = GoalMentionHTML.references(in: html)
        if next == references, (self.model as? RemoteHost) === (model as? RemoteHost), following { return }
        references = next; self.model = model; pending = false
        hosts = next.isEmpty ? nil : GoalMentionHosts.shared.$revision.dropFirst().sink { [weak self] _ in self?.schedule() }
        follow()
    }
    /// The page is hidden until it's shown again (a discussion's spare view).
    func stop() { generation += 1; following = false; references = []; hosts = nil; shown = [:]; model = nil }
    func fill(_ html: String) -> String { references.isEmpty || !ready ? html : GoalMentionHTML.fill(html, shown, missing: missing) }
    /// The page took what was sent to it; goals that changed meanwhile are shown now.
    func settled() { if pending { pending = false; apply(references) } }

    /// Resolves the page's references and waits for the next change to any.
    private func follow() {
        generation += 1; following = true
        let generation = generation, sources = GoalMentionHosts.shared.sources
        ready = !sources.isEmpty
        guard !references.isEmpty else { shown = [:]; missing = nil; return }
        withObservationTracking {
            shown = GoalMentionHosts.shared.resolve(references, on: model)
        } onChange: { [weak self] in
            MainActor.assumeIsolated { if self?.generation == generation { self?.schedule() } }
        }
        missing = GoalMentions.missingNote(sources)
    }
    private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            scheduled = false
            guard !references.isEmpty else { return }
            let before = shown, note = missing, wasReady = ready
            follow()
            let changed = references.filter { [shown, missing] in !wasReady || before[$0] != shown[$0] || (note != missing && shown[$0] == nil) }
            guard ready, !changed.isEmpty else { return }
            if busy() { pending = true } else { apply(changed) }
        }
    }
    private func apply(_ changed: [String]) {
        view?.evaluateJavaScript(GoalMentionHTML.updateScript(Dictionary(uniqueKeysWithValues: changed.map { [shown] in ($0, shown[$0]) }), missing: missing), completionHandler: nil)
        #if DEBUG || YMUX_PROBE
        updates += 1
        #endif
    }
    #if DEBUG || YMUX_PROBE
    private(set) var updates = 0
    #endif
}

/// A line of Markdown as native text, with the goals it mentions (#478) as the discussion shows
/// them: the status's mark, the current title, and the host and status in words. Opening a
/// link is the caller's (`openURL`).
struct GoalMentionText: View {
    let source: String
    let model: any WorkspaceHost
    @ObservedObject private var hosts = GoalMentionHosts.shared
    @Environment(\.workspaceTheme) private var theme
    init(_ source: String, model: any WorkspaceHost) { self.source = source; self.model = model }

    var body: some View {
        let text = LedgerMarkdown.attributedInline(source), spans = text.goalMentions
        if spans.isEmpty { Text(text) } else { mentions(in: text, spans) }
    }
    private func mentions(in text: AttributedString, _ spans: [AttributedString.GoalMentionSpan]) -> Text {
        let goals = hosts.resolve(spans.map(\.id), on: model), missing = GoalMentions.missingNote(hosts.sources)
        // Read here, so the text follows a host that goes on or off line.
        let _ = hosts.revision
        var result = Text(verbatim: ""), end = text.startIndex
        for span in spans {
            guard let mention = goals[span.id] ?? (span.label == nil ? nil : .notFound(span.id, note: missing)) else { continue }
            result = result + Text(AttributedString(text[end..<span.range.lowerBound])) + chip(mention, id: span.id, entryID: span.entryID)
            end = span.range.upperBound
        }
        return result + Text(AttributedString(text[end...]))
    }
    private func chip(_ mention: GoalMention, id: String, entryID: String?) -> Text {
        var title = AttributedString(GoalReference.label(mention.shownTitle, entryID: entryID)), suffix = AttributedString(mention.suffix)
        title.link = GoalReference.url(mention.goalID ?? id, entryID: entryID)
        suffix.foregroundColor = theme.secondaryTextColor
        if mention.status == .notFound || mention.offline { title.foregroundColor = theme.secondaryTextColor }
        guard let mark = mention.status.symbol else { return Text(title + suffix) }
        let color: Color = switch mention.status {
        case .needsYou: theme.attentionColor
        case .working: theme.workingColor
        default: theme.secondaryTextColor
        }
        // A no-break space holds the mark to the title's first word.
        return Text(Image(systemName: mark)).font(.system(size: 9, weight: .semibold)).foregroundColor(color).baselineOffset(1)
            + Text(verbatim: "\u{00A0}") + Text(title + suffix)
    }
}
