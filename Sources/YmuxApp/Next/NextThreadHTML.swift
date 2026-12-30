import Foundation
import YmuxCore
import YmuxProtocol

/// Discussion markup for the new interface: a quiet timeline instead of stacked
/// cards, with the lead's requests and any fixed answers shown beside the post.
@MainActor enum NextThreadHTML {
    /// A discussion page: the document shell plus one block per entry, so the
    /// page can be patched in place instead of reloaded (#121).
    struct Thread: Equatable {
        let head: Head
        let blocks: [DiscussionPatch.Block]
        var html: String { head.html + "<main id=\"thread\">" + blocks.map(\.html).joined() + "</main><div id=\"end\"></div></body></html>" }
    }

    static func thread(_ model: any WorkspaceHost, goal: Goal, entries: [GoalLedgerEntry], discussion: GoalDiscussion) -> Thread {
        let theme = model.view.state.settings.workspaceTheme
        let context = Context(model: model, goal: goal, entries: entries, visibleEntries: discussion.visibleEntries)
        let blocks = historyBlocks(discussion, threadID: goal.id) { block(context, $0) }
        return Thread(head: head(theme: theme, fontSize: model.view.state.settings.discussionTextSize, maxWidth: model.view.state.settings.discussionWidth), blocks: blocks)
    }

    /// The goal manager's (#280) or quick chat's (#303) discussion: an opening card and a
    /// window into its history, with a link that shows twenty more entries. Its entries have no edit, delete or
    /// request tools; an answer to a turn ymux started (`update`) is faded and names what started
    /// it, and a `status` entry (quick chat's model changes) is a one-line event. `showsModel`
    /// labels each answer with the session's model; quick chat leaves it out, because its model
    /// can change mid-conversation and its status lines say when.
    static func sessionThread(_ model: any WorkspaceHost, label: String, threadID: String, discussion: GoalDiscussion, brief: String, showsModel: Bool = true) -> Thread {
        let settings = model.view.state.settings
        // The opening card, where a goal's discussion shows its description.
        var blocks = [DiscussionPatch.Block(id: "brief", html: "<article id=\"brief\" class=\"brief\"><div class=\"label\">\(LedgerMarkdown.escape(label))</div><div class=\"body\">\(LedgerMarkdown.render(brief))</div></article>")]
        let names = authorNames(model.view, threadID, discussion.leading + discussion.focused + discussion.trailing)
        blocks += historyBlocks(discussion, threadID: threadID) { entry in
            let human = entry.authorID == "human"
            let name = human ? "You" : names[entry.authorID] ?? entry.author
            // The model it was written with, not the session's current one: a model change mustn't relabel earlier answers.
            let detail = human || !showsModel ? "" : entry.model ?? ""
            return DiscussionPatch.Block(id: "entry-" + entry.id, html: sessionEntry(entry, name: name, detail: detail, surface: threadID == quickChatThreadID ? .quickChat : .manager))
        }
        return Thread(head: head(theme: settings.workspaceTheme, fontSize: settings.discussionTextSize, maxWidth: settings.discussionWidth), blocks: blocks)
    }
    /// The agents' names that sign the entries, by author ID. A page that shows them redraws
    /// when one of these names changes, not when any agent does.
    static func authorNames(_ view: WorkspaceView, _ threadID: String, _ entries: [GoalLedgerEntry]) -> [String: String] {
        let ids = Set(entries.lazy.map(\.authorID).filter { $0 != "human" })
        return view.derived("authorNames", threadID + "|" + ids.sorted().joined(separator: ",")) { view in
            var names: [String: String] = [:]
            for id in ids { if let session = view.session(id) { names[id] = view.agentName(session) } }
            return names
        }
    }
    private static func historyBlocks(_ discussion: GoalDiscussion, threadID: String, render: (GoalLedgerEntry) -> DiscussionPatch.Block) -> [DiscussionPatch.Block] {
        var blocks = discussion.leading.map(render)
        if discussion.hiddenBeforeFocus > 0 {
            let count = discussion.hiddenBeforeFocus
            if discussion.hiddenCount == 0 {
                blocks.append(expandGap(count, threadID: threadID))
            } else {
                blocks.append(DiscussionPatch.Block(id: "gap-before", html: "<div id=\"gap-before\" class=\"gap\">\(count) earlier \(count == 1 ? "message" : "messages")</div>"))
            }
        }
        blocks += discussion.focused.map(render)
        if discussion.hiddenCount > 0 { blocks.append(expandGap(discussion.hiddenCount, threadID: threadID)) }
        blocks += discussion.trailing.map(render)
        return blocks
    }

    private static func expandGap(_ count: Int, threadID: String) -> DiscussionPatch.Block {
        DiscussionPatch.Block(id: "gap", html: "<div id=\"gap\" class=\"gap\"><a href=\"\(link("expand", goal: threadID))\">Show \(min(20, count)) earlier \(count == 1 ? "message" : "messages")</a><span>\(count) hidden</span></div>")
    }

    /// The `goal` value of the goal manager discussion's links.
    static let managerThreadID = "goal-manager"
    /// The `goal` value of quick chat discussion's links.
    static let quickChatThreadID = "quick-chat"
    private static func sessionEntry(_ entry: GoalLedgerEntry, name: String, detail: String, surface: InlineApp.Surface) -> String {
        let human = entry.authorID == "human", update = entry.kind == "update"
        let time = LedgerMarkdown.escape(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
        if entry.kind == "status" {
            return "<div id=\"\(LedgerMarkdown.escape("entry-" + entry.id))\" class=\"event\">\(LedgerMarkdown.inline(firstLine(entry.body)))<time>\(time)</time></div>"
        }
        var html = "<article id=\"\(LedgerMarkdown.escape("entry-" + entry.id))\" class=\"msg\(human ? " you" : "")\(update ? " update" : "")\"><div class=\"avatar\">\(human ? "Y" : LedgerMarkdown.escape(name.prefix(1).uppercased()))</div><div class=\"main\">"
        html += "<header><strong>\(LedgerMarkdown.escape(name))</strong>"
        if !detail.isEmpty { html += "<span class=\"model\">\(LedgerMarkdown.escape(detail))</span>" }
        html += "<time>\(time)</time>\(contextResendTools(entry))</header>"
        if update { html += "<div class=\"quote\">Update · in response to: " + LedgerMarkdown.inline(firstLine(entry.quotedAction ?? "ymux")) + "</div>" }
        else if let note = entry.quotedAction { html += "<div class=\"quote\">" + LedgerMarkdown.inline(firstLine(note)) + "</div>" }
        return html + "<div class=\"body\">" + InlineAppMarkup.body(entry, surface: surface) + "</div></div></article>"
    }

    /// What one entry's markup depends on. Entries are rendered once per distinct
    /// input and reused, so an update renders only new or changed entries.
    private struct Inputs: Equatable {
        let goalID: String
        let entry: GoalLedgerEntry
        let name: String
        let detail: String
        let open: [Bool]
        /// A lead's request to this Mac (#313): where it is now (#333).
        var requestStatus: String? = nil
        /// Each request's fixed answers (#400), and the ones its reply chose.
        var choices: [ActionChoices?] = []
        var chosen: [[Int]] = []
    }
    private static var rendered: [String: (inputs: Inputs, html: String)] = [:]

    /// Lookups shared by every entry of one render.
    @MainActor private final class Context {
        let model: any WorkspaceHost, goal: Goal, entries: [GoalLedgerEntry], visibleEntries: [GoalLedgerEntry]
        init(model: any WorkspaceHost, goal: Goal, entries: [GoalLedgerEntry], visibleEntries: [GoalLedgerEntry]) {
            self.model = model; self.goal = goal; self.entries = entries; self.visibleEntries = visibleEntries
        }
        lazy var names = NextThreadHTML.authorNames(model.view, goal.id, visibleEntries)
        lazy var actionHistory: ActionChoiceHistory = {
            let goalID = goal.id
            return model.view.derived("actionChoiceHistory", goalID) { view in
                view.goalLedger(goalID).reduce(into: ActionChoiceHistory()) { history, entry in
                    let isReply = entry.authorID == "human" && entry.kind == "reply" && entry.deletedAt == nil
                    history.record(entryID: entry.id, actions: entry.actions, replyTo: isReply ? entry.quotedAction : nil, body: entry.body)
                }
            }
        }()
    }

    private static func block(_ context: Context, _ entry: GoalLedgerEntry) -> DiscussionPatch.Block {
        let human = entry.authorID == "human"
        let name = human ? "You" : context.names[entry.authorID] ?? entry.author
        // The model the post was written with, not the lead's current one: changing the lead's model
        // mustn't relabel earlier posts. A post from before models were recorded shows none.
        let detail = entry.kind == "note" ? "Note from a side chat · not sent to the lead" : human ? "" : entry.model ?? ""
        let open = entry.actions.map {
            context.goal.status != "done" && entry.deletedAt == nil &&
                context.goal.humanActions.contains($0) && context.actionHistory.lastAsked[$0] == entry.id
        }
        let request = context.model.view.localTask(askedIn: entry, of: context.goal)
        // An open request's answers are the goal's; an answered one's, those it was asked with (#400).
        let choices = zip(entry.actions, open).map { action, open in open ? context.goal.choices(for: action) : entry.actionChoices?[action] }
        let chosen = zip(zip(entry.actions, open), choices).map { pair, choices -> [Int] in
            guard !pair.1, let choices else { return [] }
            return context.actionHistory.replies[entry.id]?[pair.0].map(choices.chosen) ?? []
        }
        var inputs = Inputs(goalID: context.goal.id, entry: entry, name: name, detail: detail, open: open,
                            requestStatus: request.map { task in
                                let runner = RemoteHosts.shared.localTasks
                                // This Mac's own mark (#362): the remote host doesn't know the goal is trusted.
                                let automatic = (context.model as? RemoteHost).map { runner?.startedAutomatically(host: $0.config.id, task: task.id) == true } ?? false
                                return WorkspaceView.localTaskLineStatus(task, localHostID: runner?.localHostID) + (automatic ? " · started automatically (trusted goal)" : "")
                            })
        inputs.choices = choices; inputs.chosen = chosen
        let key = context.goal.id + "/" + entry.id
        if let cached = rendered[key], cached.inputs == inputs { return DiscussionPatch.Block(id: "entry-" + entry.id, html: cached.html) }
        let html = self.entry(inputs)
        if rendered.count > 20000 { rendered.removeAll() }
        rendered[key] = (inputs, html)
        return DiscussionPatch.Block(id: "entry-" + entry.id, html: html)
    }

    static func preview(_ markdown: String, theme: WorkspaceTheme, fontSize: Double = 15) -> String { document("<div class=\"body\">" + LedgerMarkdown.render(markdown) + "</div>", theme: theme, fontSize: fontSize) }

    private static func link(_ operation: String, goal: String, value: String = "") -> String {
        var parts = URLComponents(); parts.scheme = "ymux-ledger"; parts.host = operation
        parts.queryItems = [URLQueryItem(name: "goal", value: goal), URLQueryItem(name: "action", value: value)]
        return LedgerMarkdown.escape(parts.url!.absoluteString)
    }

    private static func entry(_ inputs: Inputs) -> String {
        let entry = inputs.entry, goalID = inputs.goalID
        let id = LedgerMarkdown.escape("entry-" + entry.id)
        let time = LedgerMarkdown.escape(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
        if entry.kind == "description" {
            let edited = entry.editedAt.map { " · Edited " + LedgerMarkdown.escape($0.formatted(date: .abbreviated, time: .shortened)) } ?? ""
            return "<article id=\"\(id)\" class=\"brief\"><header><div class=\"label\">Goal · \(time)\(edited)</div>\(tools(goal: goalID, entry: entry))</header><div class=\"body\">\(LedgerMarkdown.render(entry.body))</div></article>"
        }
        let human = entry.authorID == "human"
        let name = inputs.name, detail = inputs.detail
        let body = entry.body.trimmingCharacters(in: .whitespacesAndNewlines)
        // ymux's own lines (#295), such as a background goal leaving Background and going back, are a
        // muted event line whatever their length, an alert with a warning sign: they aren't messages.
        if entry.authorID == "ymux", [BackgroundProblem.entryKind, "status"].contains(entry.kind), !body.isEmpty, !body.contains("\n") {
            let sign = entry.kind == BackgroundProblem.entryKind ? "<i class=\"sign\" aria-hidden=\"true\">⚠︎</i>" : ""
            return "<div id=\"\(id)\" class=\"event system\">\(sign)<span>\(LedgerMarkdown.escape(name))</span> " + LedgerMarkdown.inline(body) + "<time>\(time)</time>\(tools(goal: goalID, entry: entry))</div>"
        }
        // Bookkeeping entries with no prose read as a single muted line.
        // A remote lead's request to this Mac (#313) is a line too; its card is above the discussion.
        if body.isEmpty || ["status", "completion", "event"].contains(entry.kind) && body.count < 160 && !body.contains("\n") || entry.kind == GoalNotification.localTaskKind && !body.contains("\n") {
            let summary = entry.kind == "completion"
                ? "marked done: " + LedgerMarkdown.inline(firstLine(entry.quotedAction ?? body))
                : body.isEmpty ? (entry.actions.isEmpty ? "updated the goal" : "asked you to:") : LedgerMarkdown.inline(body)
            var line = "<div id=\"\(id)\" class=\"event\"><span>\(LedgerMarkdown.escape(name))</span> " + summary
            if let status = inputs.requestStatus { line += "<em class=\"state\">" + LedgerMarkdown.escape(status) + "</em>" }
            if !entry.actions.isEmpty { line += asks(inputs) }
            return line + "<time>\(time)</time>\(tools(goal: goalID, entry: entry))</div>"
        }
        var html = "<article id=\"\(id)\" class=\"msg\(human ? " you" : "")\"><div class=\"avatar\">\(human ? "Y" : name.prefix(1).uppercased())</div><div class=\"main\">"
        html += "<header><strong>\(LedgerMarkdown.escape(name))</strong>"
        if !detail.isEmpty { html += "<span class=\"model\">\(LedgerMarkdown.escape(detail))</span>" }
        html += "<time>\(time)</time>\(tools(goal: goalID, entry: entry))</header>"
        if let quoted = entry.quotedAction { html += "<div class=\"quote\">Re: " + LedgerMarkdown.inline(firstLine(quoted)) + "</div>" }
        html += "<div class=\"body\">" + InlineAppMarkup.body(entry, surface: .goal(goalID)) + "</div>"
        if entry.editedAt != nil { html += "<div class=\"edited\">Edited</div>" }
        if !entry.actions.isEmpty { html += asks(inputs) }
        return html + "</div></article>"
    }

    private static func contextResendTools(_ entry: GoalLedgerEntry) -> String {
        let icon = contextResendIcon(entry)
        return icon.isEmpty ? "" : "<span class=\"tools\">\(icon)</span>"
    }

    private static func contextResendIcon(_ entry: GoalLedgerEntry) -> String {
        guard entry.authorID != "human", entry.authorID != "ymux", entry.deletedAt == nil,
              let reports = entry.contextResends, !reports.isEmpty else { return "" }
        let title = "Application context was sent again"
        let id = LedgerMarkdown.escape("context-resend-" + entry.id)
        var html = "<span class=\"context-resend\"><button type=\"button\" aria-label=\"\(title)\" aria-describedby=\"\(id)\">↻</button>"
        html += "<span class=\"context-card\" id=\"\(id)\" role=\"tooltip\"><strong>\(title)</strong>"
        for report in reports {
            let when = report.sentAt.formatted(date: .abbreviated, time: .shortened)
            let size = report.bytes >= 1000 ? "About " + (Double(report.bytes) / 1000).formatted(.number.precision(.fractionLength(0))) + " KB"
                : "About " + report.bytes.formatted() + " bytes"
            let details = (report.earlierTurn ? "Earlier turn · " : "") + when + " · " + size
            html += "<span class=\"context-report\"><span>\(LedgerMarkdown.escape(report.reasons.joined(separator: " ")))</span>"
            html += "<small>\(LedgerMarkdown.escape(details))</small></span>"
        }
        return html + "</span></span>"
    }

    private static func tools(goal: String, entry: GoalLedgerEntry) -> String {
        let icon = contextResendIcon(entry)
        var html = "<span class=\"tools\">\(icon)"
        html += "<a class=\"copy-link\" href=\"\(link("copy", goal: goal, value: entry.id))\">Copy link</a>"
        if entry.canModify { html += "<a href=\"\(link("edit", goal: goal, value: entry.id))\">Edit</a>" }
        if entry.canDelete { html += "<a href=\"\(link("delete", goal: goal, value: entry.id))\">Delete</a>" }
        return html + "</span>"
    }

    /// Open requests can be answered from their post; history shows what was chosen.
    private static func asks(_ inputs: Inputs) -> String {
        let entry = inputs.entry
        var html = "<ul class=\"asks\">"
        for (index, (action, open)) in zip(entry.actions, inputs.open).enumerated() {
            html += "<li class=\"\(open ? "open" : "closed")\"><span class=\"tag\">\(open ? "Needs you" : "Asked")</span>" + LedgerMarkdown.inline(firstLine(action))
            if index < inputs.choices.count, let choices = inputs.choices[index] {
                if open {
                    html += choiceButtons(choices, goalID: inputs.goalID, entryID: entry.id, index: index)
                } else {
                    let chosen = inputs.chosen[index]
                    html += "<span class=\"opts\">" + choices.options.enumerated().map { i, option in
                        chosen.contains(i) ? "<span class=\"opt chosen\">✓ " + LedgerMarkdown.inline(option) + "</span>" : "<span class=\"opt\">" + LedgerMarkdown.inline(option) + "</span>"
                    }.joined() + "</span>"
                }
            }
            html += "</li>"
        }
        return html + "</ul>"
    }

    private static func choiceButtons(_ choices: ActionChoices, goalID: String, entryID: String, index: Int) -> String {
        let goal = LedgerMarkdown.escape(goalID), entry = LedgerMarkdown.escape(entryID)
        let options = choices.options.map { option in
            let value = LedgerMarkdown.escape(option)
            let label = LedgerMarkdown.escape(LedgerMarkdown.plainInline(option))
            if choices.allowsSeveral {
                return "<label class=\"opt choice\"><input class=\"choice-option\" type=\"checkbox\" value=\"\(value)\">\(label)</label>"
            }
            return "<button class=\"opt choice choice-option\" type=\"button\" value=\"\(value)\">\(label)</button>"
        }.joined()
        let send = choices.allowsSeveral ? "<button class=\"opt choice choice-send\" type=\"button\" disabled>Send</button>" : ""
        return "<span class=\"opts\" data-choice-goal=\"\(goal)\" data-choice-entry=\"\(entry)\" data-choice-index=\"\(index)\">" + options + send + "</span>"
    }

    private static func firstLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init) ?? text
    }

    static func document(_ body: String, theme: WorkspaceTheme, fontSize: Double = 15, maxWidth: Double? = nil) -> String {
        head(theme: theme, fontSize: fontSize, maxWidth: maxWidth).html + body + "<div id=\"end\"></div></body></html>"
    }

    /// Only the color sheet can change without affecting layout or document policy.
    struct Head: Equatable {
        let colors: String
        let base: String
        var html: String { base + "<style id=\"thread-colors\">\(colors)</style></head><body>" }
        /// This head in `theme`'s colors, as `head(theme:)` makes it with the same layout settings.
        @MainActor func recolored(_ theme: WorkspaceTheme) -> Head { Head(colors: NextThreadHTML.colors(theme), base: base) }
    }

    /// Everything up to and including `<body>`; it changes only with appearance settings. With a
    /// math renderer (#317) it always carries its stylesheet and font source, page with math or
    /// not, so a reply that adds math is patched in and goal switches stay in place (#270).
    static func head(theme: WorkspaceTheme, fontSize: Double = 15, maxWidth: Double? = nil) -> Head {
        let layout = maxWidth.map { "body{margin-inline:auto;max-width:\($0)px}" } ?? ""
        return Head(colors: colors(theme), base: """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src https: http: ymux-asset:\(LedgerMath.fontPolicy); style-src 'unsafe-inline'; script-src 'none'; base-uri 'none'; form-action 'none'">
        <style>html{font-size:\(Settings.textSize(fontSize, default: 15))px}\(css)\(InlineAppMarkup.css)\(layout)\(LedgerMath.pageStyle)</style>
        """)
    }

    private static func colors(_ theme: WorkspaceTheme) -> String { palette(theme) + GoalMentionHTML.style(theme) }

    /// The user's theme overrides the default palette. Code blocks fall back to the
    /// surface color when the theme's code color matches its background.
    private static func palette(_ t: WorkspaceTheme) -> String {
        let code = t.code.lowercased() == t.background.lowercased() ? t.surface : t.code
        // Links take the theme's link color; the accent marks only the "you" avatar and targets (#181).
        return ":root{--text:#\(t.color(.text));--muted:#\(t.color(.secondaryText));--faint:#\(t.color(.mutedText));--line:#\(t.color(.border));--accent:#\(t.accent);--link:#\(t.color(.link));--raised:#\(t.surface);--code:#\(code);--you:#\(t.surface);--ask:#\(t.color(.attention));--ask-bg:#\(WorkspaceTheme.mix(t.color(.attention), t.background, 0.12))}.you .avatar{color:#\(t.background)}"
    }

    /// Make room for the card above the icon when the post is near the reply box.
    static let contextCardPlacement = #"""
    (() => {
      const place = (badge) => {
        const card = badge.querySelector('.context-card')
        const row = badge.closest('.tools')
        if (!card || !row || getComputedStyle(card).display === 'none') return
        card.style.removeProperty('--context-card-height')
        const rect = row.getBoundingClientRect()
        const below = innerHeight - rect.bottom, above = rect.top
        const flip = card.offsetHeight + 4 > below && above > below
        card.classList.toggle('above', flip)
        const room = flip ? above : below
        card.style.setProperty('--context-card-height', Math.max(0, room - 4) + 'px')
      }
      const update = () => document.querySelectorAll('.context-resend:is(:hover,:focus-within,[data-resend-hover],[data-resend-focus])').forEach(place)
      for (const [enter, leave, attribute] of [
        ['pointerover', 'pointerout', 'data-resend-hover'], ['focusin', 'focusout', 'data-resend-focus']
      ]) {
        document.addEventListener(enter, e => {
          const badge = e.target.closest?.('.context-resend')
          if (!badge) return
          badge.setAttribute(attribute, '')
          place(badge)
        })
        document.addEventListener(leave, e => {
          const badge = e.target.closest?.('.context-resend')
          if (badge && !badge.contains(e.relatedTarget)) badge.removeAttribute(attribute)
        })
      }
      addEventListener('resize', update)
      addEventListener('scroll', update, {passive: true})
    })()
    """#

    /// Cells use `break-word`: the body's `anywhere` also shrinks a cell's minimum width to one
    /// character, so a short column beside a long one broke after every letter (#251).
    private static let css = """
    :root{color-scheme:light dark;--text:#1d1d1f;--muted:#6e6e73;--faint:#8e8e93;--line:rgba(0,0,0,.09);--raised:rgba(0,0,0,.035);--code:rgba(0,0,0,.05);--accent:#0a84ff;--you:rgba(10,132,255,.07);--ask:#c96a00;--ask-bg:rgba(255,149,0,.10)}
    @media(prefers-color-scheme:dark){:root{--text:#e8e8ed;--muted:#a1a1a6;--faint:#7c7c80;--line:rgba(255,255,255,.08);--raised:rgba(255,255,255,.04);--code:rgba(255,255,255,.07);--accent:#4ea3ff;--you:rgba(78,163,255,.08);--ask:#ffb340;--ask-bg:rgba(255,159,10,.12)}}
    *{box-sizing:border-box}html{-webkit-text-size-adjust:none}
    body{margin:0;padding:18px 24px 28px;background:transparent;color:var(--text);font:1rem/1.55 -apple-system,BlinkMacSystemFont,sans-serif;overflow-wrap:anywhere;max-width:860px}
    a{color:var(--link,var(--accent));text-decoration:none}a:hover{text-decoration:underline}
    p{margin:.45em 0}h1,h2,h3,h4{font-size:1rem;line-height:1.4;margin:1em 0 .35em}h1,h2{font-size:1.077rem}
    ul,ol{padding-left:20px;margin:.4em 0}li{margin:.15em 0}
    pre{overflow:auto;background:var(--code);padding:10px 12px;border-radius:6px;white-space:pre;overflow-wrap:normal;margin:.6em 0}
    code{font:0.885rem/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;background:var(--code);border-radius:4px;padding:1px 4px}pre code{padding:0;background:none}
    blockquote{margin:.6em 0;padding:0 12px;border-left:2px solid var(--line);color:var(--muted)}
    img{display:block;max-width:100%;height:auto;margin:8px 0;border-radius:6px}
    hr{border:0;border-top:1px solid var(--line);margin:14px 0}
    .table{overflow:auto}table{border-collapse:collapse;font-size:0.923rem;margin:.6em 0}td,th{border-bottom:1px solid var(--line);padding:5px 12px 5px 0;text-align:left;overflow-wrap:break-word}th{color:var(--muted);font-weight:600}
    .brief{padding:12px 14px;margin:0 0 20px;border-radius:8px;background:var(--raised)}
    .brief .label{font-size:0.846rem;font-weight:600;letter-spacing:.02em;color:var(--muted);text-transform:uppercase}
    .msg{position:relative;padding:10px 8px 10px 42px;margin:0 -8px;border-radius:8px}
    .msg+.msg,.event+.msg,.msg+.event{border-top:1px solid var(--line);border-radius:0}
    .msg.you{background:var(--you);border-radius:8px;border-top-color:transparent}.msg.you+.msg{border-top-color:transparent}
    .avatar{position:absolute;left:8px;top:10px;width:24px;height:24px;border-radius:50%;background:var(--raised);color:var(--muted);font-size:0.846rem;font-weight:600;display:flex;align-items:center;justify-content:center;margin-top:1px}
    .you .avatar{background:var(--accent);color:white}
    .main{min-width:0;flex:1}
    header{display:flex;gap:8px;align-items:baseline;flex-wrap:wrap}header strong{font-weight:600}
    .model{font-size:0.846rem;color:var(--faint)}time{font-size:0.846rem;color:var(--faint)}
    .tools{position:relative;margin-left:auto;display:flex;align-items:baseline;gap:10px;font-size:0.846rem;font-weight:400}
    .tools a{opacity:0;color:var(--muted);white-space:nowrap}.msg:hover .tools a,.event:hover .tools a,.brief:hover .tools a,.tools:focus-within a{opacity:1}
    .tools .copy-link{display:inline-block;min-width:4.6em;text-align:center}
    .tools .copied{opacity:1;color:var(--link)}
    .context-resend button{appearance:none;background:none;border:0;color:var(--muted);font:inherit;font-size:1rem;line-height:1;padding:0 2px;cursor:help}
    .context-resend button:focus-visible{outline:2px solid var(--link);border-radius:3px}
    .context-card{display:none;position:absolute;z-index:4;right:0;top:100%;width:min(19rem,calc(100vw - 60px));max-height:min(55vh,var(--context-card-height,55vh));overflow:auto;
      background:var(--raised);color:var(--text);border:1px solid var(--line);border-radius:8px;padding:9px 11px;box-shadow:0 4px 12px #0003;line-height:1.45}
    .context-card.above{top:auto;bottom:100%}
    .context-resend:is(:hover,:focus-within,[data-resend-hover],[data-resend-focus]) .context-card{display:block}
    .context-report{display:block;margin-top:5px}.context-report+.context-report{border-top:1px solid var(--line);padding-top:5px}
    .context-report small{display:block;color:var(--muted);font-size:0.77rem;margin-top:2px}
    .quote{font-size:0.923rem;color:var(--muted);margin-top:2px}.msg.update .body{color:var(--muted)}.msg.update header strong{font-weight:500;color:var(--muted)}
    .body>:first-child{margin-top:.2em}.body>:last-child{margin-bottom:0}
    .edited{font-size:0.846rem;color:var(--faint);margin-top:4px}
    .event{display:flex;gap:6px;align-items:baseline;flex-wrap:wrap;padding:7px 0 7px 34px;color:var(--muted);font-size:0.923rem}.event>span{font-weight:600}.event .sign{font-style:normal;margin-left:-18px;width:12px}.event time{margin-left:4px}.event .state{font-style:normal;padding:0 7px;border:1px solid var(--line);border-radius:9px;font-size:0.846rem}
    .asks{list-style:none;padding:0;margin:8px 0 0;display:grid;gap:4px}
    .asks li{font-size:0.962rem;padding:1px 0 1px 10px;border-left:2px solid var(--line);color:var(--muted)}
    .asks li.open{border-left-color:var(--ask);color:var(--text)}
    .asks .opts{display:flex;flex-wrap:wrap;gap:4px;margin:4px 0 1px}.asks .opt{font-size:0.85rem;line-height:1.5;border:1px solid var(--line);border-radius:10px;padding:0 8px;color:var(--muted)}.asks .opt.chosen{border-color:var(--accent);color:var(--text);font-weight:600}
    .asks .choice{font-family:inherit;text-align:left;display:inline-flex;align-items:center;gap:4px;background:var(--raised);color:var(--link);cursor:pointer}
    .asks .choice:hover,.asks .choice:has(input:checked){border-color:var(--link)}.asks .choice input{margin:0;accent-color:var(--accent)}
    .asks .choice:disabled{opacity:.5;cursor:default}.asks .choice:focus-visible{outline:2px solid var(--link);outline-offset:1px}
    .tag{font-size:0.808rem;font-weight:700;text-transform:uppercase;letter-spacing:.03em;margin-right:8px;color:var(--faint)}.open .tag{color:var(--ask)}
    #thread>[id^="entry-"]{scroll-margin-top:10px}
    .entry.target,.msg.target,.event.target,.brief.target{box-shadow:0 0 0 2px var(--accent);border-radius:8px}
    @media(prefers-reduced-motion:no-preference){
      .target.reveal-fading{box-shadow:0 0 0 2px transparent;transition:box-shadow .2s ease-out}
    }
    .event .asks{flex-basis:100%;margin-top:4px}
    .gap{display:flex;gap:10px;justify-content:center;align-items:baseline;padding:10px;margin:4px 0 12px;color:var(--faint);font-size:0.923rem}.gap a{font-weight:600}.gap.target{box-shadow:0 0 0 2px var(--accent);border-radius:8px}.gap.target::after{content:"↩ to show earlier";color:var(--muted);font-size:0.846rem}
    """
}
