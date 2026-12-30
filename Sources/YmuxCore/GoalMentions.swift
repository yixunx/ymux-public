import Foundation
import YmuxProtocol

/// Which goals a text's goal links and bare IDs mean (#478), over this Mac's goals and its
/// remote hosts'. Agents don't know what this Mac calls a host, and a link carries only the
/// goal's ID, so the app that shows the text looks it up in what it has of every host; a host
/// that isn't connected still has its last snapshot.
public enum GoalMentions {
    /// A host the app has a view of; `hostID` is nil for this Mac.
    public struct Source {
        public let hostID: String?
        public let name: String
        public let view: WorkspaceView
        public let offline: Bool
        public init(hostID: String?, name: String, view: WorkspaceView, offline: Bool = false) {
            self.hostID = hostID; self.name = name; self.view = view; self.offline = offline
        }
    }

    /// What one host has for an ID.
    struct Match: Equatable {
        let id: String, title: String, phase: GoalPhase
        /// The host's copy of a goal that moved away or is still arriving (#307).
        let yields: Bool
    }

    /// The goals `references` (IDs as the text has them) mean, for a page of `page`'s host (nil
    /// for this Mac). A goal that several hosts have is the one a click opens
    /// (`NextWorkspaceView.host(of:local:)`): this Mac's, unless it yields to another host's.
    /// An 8-character ID must be the start of exactly one goal's. An ID no goal has isn't in
    /// the result. `sources` are in the order the window looks: this Mac, then each remote host.
    ///
    /// A body or observer that calls this is told when one of these goals' title or status
    /// changes, or one appears or goes, not when anything else of the hosts does.
    public static func resolve(_ references: [String], page: String?, sources: [Source]) -> [String: GoalMention] {
        guard !references.isEmpty else { return [:] }
        let found = sources.map { $0.view.goalMentionMatches(references) }
        var result: [String: GoalMention] = [:]
        for reference in Set(references) {
            let matches = zip(sources, found).flatMap { source, matches in (matches[reference] ?? []).map { (source, $0) } }
            guard Set(matches.map(\.1.id)).count == 1, let (source, match) = matches.first(where: { !$0.1.yields }) ?? matches.first else { continue }
            result[reference] = GoalMention(goalID: match.id, title: match.title, status: match.phase.mentionStatus,
                                            host: source.hostID == page ? nil : source.name, offline: source.offline)
        }
        return result
    }

    /// Why a linked goal may be missing: hosts that can't be asked now.
    public static func missingNote(_ sources: [Source]) -> String? {
        let names = sources.filter(\.offline).map(\.name)
        return names.isEmpty ? nil : "It may be newer than what ymux has of \(names.joined(separator: ", ")), which \(names.count == 1 ? "is" : "are") offline."
    }
}

extension GoalPhase {
    public var mentionStatus: GoalMention.Status {
        switch self {
        case .needsYou: .needsYou
        case .working: .working
        case .waiting: .waiting
        case .idle: .idle
        case .snoozed: .snoozed
        case .done: .done
        }
    }
}

extension WorkspaceView {
    /// This host's goals for each ID of `references`, tracked as one query.
    func goalMentionMatches(_ references: [String]) -> [String: [GoalMentions.Match]] {
        derived("goalMentions", references.joined(separator: " ")) { view in
            var result: [String: [GoalMentions.Match]] = [:]
            for reference in references where result[reference] == nil {
                let goals = view.goals(forReference: reference)
                if !goals.isEmpty {
                    result[reference] = goals.map { .init(id: $0.id, title: $0.title, phase: view.phase(of: $0), yields: $0.move.map { $0.stage != .leaving } ?? false) }
                }
            }
            return result
        }
    }
    /// The goals an ID in a text may mean: the one with that ID, or those whose UUID it starts.
    func goals(forReference reference: String) -> [Goal] {
        if let goal = indexedGoal(reference) { return [goal] }
        guard GoalReference.isBareID(reference) else { return [] }
        let goals = state.goals ?? [], id = reference.lowercased()
        let candidates = (caches.goalPrefixes(goals)[String(id.prefix(8))] ?? []).map { goals[$0] }
        return id.count == 8 ? candidates : candidates.filter { $0.id.lowercased() == id }
    }
}

/// The HTML of goal links and bare goal IDs in a page (#478).
///
/// Rendered Markdown is cached by its text and pages compare their blocks' HTML, so what's in
/// it doesn't say which goal it is: `anchor` writes a placeholder with the ID as authored.
/// What the goal is now is filled in as the HTML goes to the page (`fill`), and a later change
/// edits only the placeholders it's about, in the page (`updateScript`). A status change then
/// renders no Markdown, rebuilds no discussion and compares no blocks.
public enum GoalMentionHTML {
    /// The start of every placeholder. Text is escaped, so a message can't contain one.
    private static let opening = "<a class=\"goal-ref\" "

    /// The placeholder of a goal link (with `label`, what the agent called it) or of a bare ID.
    /// Unfilled, a link is an ordinary link and an ID plain text.
    static func anchor(_ id: String, entryID: String?, label: (text: String, html: String)?, code: Bool) -> String {
        let id = LedgerMarkdown.escape(id)
        guard let label else { return opening + "data-g=\"\(id)\"" + (code ? " data-c><code>\(id)</code></a>" : ">\(id)</a>") }
        let entry = entryID.map { " data-entry=\"\($0)\"" } ?? ""
        let href = LedgerMarkdown.escape(GoalReference.address(id, entryID: entryID))
        return opening + "data-g=\"\(id)\"\(entry) data-l=\"\(LedgerMarkdown.escape(label.text))\" href=\"\(href)\">\(label.html)</a>"
    }

    /// The IDs `html`'s placeholders have, in order and once each.
    public static func references(in html: String) -> [String] {
        var seen = Set<String>(), result: [String] = []
        scan(html) { _, id, _, _ in if seen.insert(id).inserted { result.append(id) } }
        return result
    }

    /// `html` with each placeholder showing its goal. An ID with no mention stays as written;
    /// a link with none says it wasn't found.
    public static func fill(_ html: String, _ mentions: [String: GoalMention], missing: String? = nil) -> String {
        var result = "", end = html.startIndex
        scan(html) { range, id, label, attributes in
            guard let mention = mentions[id] ?? (label == nil ? nil : .notFound(id, note: missing)) else { return }
            let parts = Parts(id, mention, label: label, entryID: value("data-entry", in: attributes))
            result += html[end..<range.lowerBound]
            result += "<a class=\"\(parts.cls)\" \(attributes)" + (label == nil ? " href=\"\(parts.href)\"" : "").appending(" title=\"\(LedgerMarkdown.escape(parts.help))\">")
            result += "<span class=\"gm\">\(parts.mark)</span><span class=\"gt\">\(LedgerMarkdown.escape(parts.title))</span><span class=\"gs\">\(LedgerMarkdown.escape(parts.suffix))</span></a>"
            end = range.upperBound
        }
        return end == html.startIndex ? html : result + html[end...]
    }

    private struct Parts {
        let cls: String, href: String, help: String, mark: String, title: String, suffix: String
        init(_ id: String, _ mention: GoalMention, label: String?, entryID: String? = nil) {
            cls = "goal-ref goal-chip g-\(mention.status.rawValue)" + (mention.offline ? " g-offline" : "")
            href = "ymux://goal?id=" + (mention.goalID ?? id)
            help = mention.help(label: label); mark = GoalMentionHTML.mark(mention.status)
            title = GoalReference.label(mention.shownTitle, entryID: entryID); suffix = mention.suffix
        }
    }

    /// Calls `found` with each placeholder's range, ID, label and attributes (without `class` and
    /// a link's closing bracket), which only `anchor` writes.
    private static func scan(_ html: String, _ found: (Range<String.Index>, String, String?, Substring) -> Void) {
        var rest = html.startIndex
        while let start = html.range(of: opening, options: .literal, range: rest..<html.endIndex) {
            guard let bracket = html.range(of: ">", options: .literal, range: start.upperBound..<html.endIndex),
                  let close = html.range(of: "</a>", options: .literal, range: bracket.upperBound..<html.endIndex) else { return }
            let attributes = html[start.upperBound..<bracket.lowerBound]
            if let id = value("data-g", in: attributes) { found(start.lowerBound..<close.upperBound, id, value("data-l", in: attributes), attributes) }
            rest = close.upperBound
        }
    }
    private static func value(_ name: String, in attributes: Substring) -> String? {
        guard let start = attributes.range(of: name + "=\"", options: .literal), let end = attributes[start.upperBound...].firstIndex(of: "\"") else { return nil }
        return LedgerMarkdown.unescape(String(attributes[start.upperBound..<end]))
    }

    /// The status's mark, as the sidebar's (`StatusMark`): a dot, or an outline with an icon.
    private static func mark(_ status: GoalMention.Status) -> String {
        func svg(_ shape: String) -> String { "<svg viewBox=\"0 0 12 12\" aria-hidden=\"true\">\(shape)</svg>" }
        switch status {
        case .needsYou, .working: return svg("<circle cx=\"6\" cy=\"6\" r=\"3.6\" fill=\"currentColor\"/>")
        case .idle: return svg("<circle cx=\"6\" cy=\"6\" r=\"4.2\"/>")
        case .waiting: return svg("<circle cx=\"6\" cy=\"6\" r=\"4.6\"/><path d=\"M6 3.3V6l1.8 1.2\"/>")
        case .snoozed: return svg("<path d=\"M9.9 7.4A4.3 4.3 0 1 1 4.9 1.9a3.4 3.4 0 0 0 5 5.5z\"/>")
        case .done: return svg("<path d=\"M2.2 6.4l2.6 2.7 5-6\"/>")
        case .notFound: return ""
        }
    }

    /// Styles for the pages that show agents' text: quiet inside a sentence, with the mark held
    /// to the title's first character.
    public static func style(_ theme: WorkspaceTheme) -> String {
        let text = theme.color(.text), muted = theme.color(.secondaryText)
        return """
        a.goal-ref:not([href]){color:inherit;text-decoration:none;cursor:inherit}
        a.goal-chip{position:relative;padding:.06em .36em .1em 1.32em;border-radius:4px;background:#\(WorkspaceTheme.mix(text, theme.background, 0.08));color:#\(theme.color(.link));text-decoration:none}
        a.goal-chip:hover{text-decoration:none;background:#\(WorkspaceTheme.mix(text, theme.background, 0.15))}
        a.goal-chip .gm{position:absolute;left:.36em;top:-.06em;color:#\(muted);line-height:inherit}
        a.goal-chip .gm svg{width:.76em;height:.76em;vertical-align:-.04em;fill:none;stroke:currentColor;stroke-width:1.5;stroke-linecap:round;stroke-linejoin:round}
        a.goal-chip.g-needsYou .gm{color:#\(theme.color(.attention))}a.goal-chip.g-working .gm{color:#\(theme.color(.working))}
        a.goal-chip .gs{color:#\(muted);font-size:.9em;font-weight:400;font-style:normal}
        a.goal-chip.g-notFound,a.goal-chip.g-offline{color:#\(muted)}a.goal-chip.g-notFound{padding-left:.36em}
        """
    }

    /// An app-evaluated script that shows `changes` in the page, in place: nil puts a bare ID back.
    /// It edits the text inside the chips it's about and nothing else, so a selection and a draft
    /// stay, and keeps the first line on screen (or the end, for a reader who's there) where it is
    /// when a longer title moves the text.
    public static func updateScript(_ changes: [String: GoalMention?], missing: String? = nil) -> String {
        let list = changes.map { id, mention -> [String: Any] in
            // The label is the page's; a link's tooltip adds it there.
            func parts(_ mention: GoalMention, label: String?) -> [String: Any] {
                let parts = Parts(id, mention, label: label)
                return ["c": parts.cls, "h": parts.href, "t": parts.title, "s": parts.suffix, "m": parts.mark, "p": parts.help]
            }
            // A label's tooltip has a line the script fills in: the label is the page's, not the caller's.
            return ["g": id, "bare": mention.map { parts($0, label: nil) } as Any? ?? NSNull(),
                    "link": parts(mention ?? .notFound(id, note: missing), label: labelMark), "title": mention?.title as Any? ?? NSNull()]
        }
        let json = String(data: (try? JSONSerialization.data(withJSONObject: list)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        return #"""
        (()=>{const all=[...document.querySelectorAll('a.goal-ref')];if(!all.length)return 0;
        const by=new Map(\#(json).map(c=>[c.g,c])),hits=all.filter(a=>by.has(a.dataset.g));if(!hits.length)return 0;
        const end=window.__ymuxPin?window.__ymuxPin.end:window.innerHeight+window.scrollY>=document.documentElement.scrollHeight-2;
        const top=window.scrollY,from=top>0&&!end?[...document.querySelectorAll('p,li,h1,h2,h3,h4,h5,h6,tr,pre,blockquote,.event,.msg,article')].find(e=>{const r=e.getBoundingClientRect();return r.height&&r.top>=0}):null;
        const before=from&&from.getBoundingClientRect().top;
        const put=(e,t)=>{if(e.textContent===t)return;if(e.childNodes.length===1&&e.firstChild.nodeType===3)e.firstChild.data=t;else e.textContent=t};
        let n=0;
        for(const a of hits){const c=by.get(a.dataset.g),link=a.dataset.l!==undefined,s=link?c.link:c.bare;n++;
        if(!s){a.className='goal-ref';a.removeAttribute('href');a.removeAttribute('title');const t=document.createTextNode(a.dataset.g);
        if(a.dataset.c!==undefined){const k=document.createElement('code');k.append(t);a.replaceChildren(k)}else a.replaceChildren(t);continue}
        if(!a.querySelector(':scope>.gt'))a.innerHTML='<span class="gm"></span><span class="gt"></span><span class="gs"></span>';
        if(a.className!==s.c)a.className=s.c;
        const entry=a.dataset.entry;
        a.setAttribute('href',s.h+(entry?'&entry='+entry:''));
        a.title=link?s.p.split('\n').filter(l=>!(a.dataset.l===c.title&&l.includes('\uE002'))).join('\n').replace('\uE002',()=>a.dataset.l):s.p;
        const m=a.querySelector(':scope>.gm');if(m.innerHTML!==s.m&&m.dataset.m!==s.m){m.innerHTML=s.m;m.dataset.m=s.m}
        put(a.querySelector(':scope>.gt'),s.t+(entry?' · message':''));put(a.querySelector(':scope>.gs'),s.s)}
        if(end&&document.getElementById('thread'))window.scrollTo(0,document.documentElement.scrollHeight);
        else if(from){const d=from.getBoundingClientRect().top-before;if(d)window.scrollBy(0,d)}
        return n})()
        """#
    }
    /// Stands for a link's label in the script's tooltips.
    private static let labelMark = "\u{E002}"
}
