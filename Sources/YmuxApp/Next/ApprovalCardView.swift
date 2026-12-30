import SwiftUI
import YmuxCore
import YmuxProtocol

/// What an agent asks the user, answered in place: an approval or questions, from any provider. Needs you,
/// Inbox, the goal manager and quick chat show it, and the agent panel when none of them has the agent.
/// ⇧⌘J focuses its first choice; the arrow keys choose and ↩ submits.
struct ApprovalCardView: View {
    @LiveModel var model: any WorkspaceHost
    let request: Attention
    let card: AgentRequestCard
    var showViewAgent = true
    /// Where the card is, for the focus outline.
    var region: FocusRegion = .discussion
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspaceKeyboard) private var keyboard

    @State private var sending = false
    /// The answer was taken; the request leaves the list once the agent confirms it.
    @State private var sent = false
    @State private var errorMessage: String?
    @State private var showRuleBuilder = false
    @State private var scope: RuleScope = .session
    @State private var rulePattern = ""
    @State private var rulePatterns: [String]?
    @State private var picked: [String: Set<Int>] = [:]
    @State private var typed: [String: String] = [:]
    @State private var stop = 0
    @FocusState private var focused: Bool

    private enum RuleScope: String, CaseIterable {
        case session = "This session"
        case forever = "Forever"
    }
    /// What the arrow keys move between, in screen order.
    private enum Stop: Equatable { case terminal, option(Int), choice(question: Int, Int), submit }

    private var busy: Bool { sending || sent }
    private var validRule: Bool { rulePatterns?.allSatisfy(AgyApprovalRule.isValid) ?? AgyApprovalRule.isValid(rulePattern) }
    private func select(_ suggestion: AgentRequestCard.RuleSuggestion) {
        rulePattern = suggestion.pattern
        rulePatterns = suggestion.patterns?.isEmpty == false ? suggestion.patterns : nil
    }
    private var session: Session? { model.view.session(request.sessionID) }
    /// One question with one answer is answered by the click on it.
    private var answersAtOnce: Bool { card.questions.count == 1 && !card.questions[0].multiple && !card.questions[0].choices.contains { $0.preview != nil } }
    private var answers: [String: [String]] {
        Dictionary(card.questions.map { question in
            let own = (typed[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen = (picked[question.id] ?? []).sorted().filter { question.choices.indices.contains($0) }.map { question.choices[$0].label }
            // An answer in the user's own words replaces a single choice and joins several.
            return (question.id, own.isEmpty ? chosen : question.multiple ? chosen + [own] : [own])
        }, uniquingKeysWith: { $1 })
    }
    private var stops: [Stop] {
        if card.inTerminal { return [.terminal] }
        guard !card.questions.isEmpty else { return card.options.indices.map(Stop.option) }
        let choices = card.questions.indices.flatMap { q in card.questions[q].choices.indices.map { Stop.choice(question: q, $0) } }
        // Dismiss is reached from a choice, so that ↩ on a card just focused never closes it.
        return choices + (answersAtOnce ? [] : [.submit]) + (choices.isEmpty ? [] : card.options.indices.map(Stop.option))
    }
    private func isCurrent(_ candidate: Stop) -> Bool { focused && stops.indices.contains(stop) && stops[stop] == candidate }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            subject
            if let reason = card.reason {
                Text(reason).font(.caption).foregroundStyle(theme.secondaryTextColor).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if !card.questions.isEmpty { questions }
            if card.inTerminal {
                HStack(spacing: 8) {
                    Button("Answer in terminal") { openTerminal() }.attentionProminent(theme).controlSize(.small).modifier(ChoiceHighlight(on: isCurrent(.terminal)))
                    Text("ymux can show this request here, but only the agent's terminal takes the answer.")
                        .font(.caption).foregroundStyle(theme.secondaryTextColor).fixedSize(horizontal: false, vertical: true)
                }
            } else if card.questions.isEmpty { options }
            if showRuleBuilder && card.supportsRuleBuilder { ruleBuilder(card) }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(theme.dangerColor).fixedSize(horizontal: false, vertical: true)
            }
            if focused, stops.count > 1, !busy { Text("↑↓ choose · ↩ submit").font(.caption2).foregroundStyle(theme.secondaryTextColor) }
        }
        .padding(10)
        .background(theme.backgroundColor.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? Color.accentColor.opacity(0.85) : theme.attentionColor.opacity(0.35), lineWidth: focused ? 2 : 1))
        .focusable(!busy)
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.upArrow) { move(-1) }
        .onKeyPress(.downArrow) { move(1) }
        .onKeyPress(.leftArrow) { move(-1) }
        .onKeyPress(.rightArrow) { move(1) }
        .onKeyPress(.return) { activate() }
        .onAppear {
            takePendingFocus()
            for question in card.questions where typed[question.id] == nil { typed[question.id] = question.prefill }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusAttention)) { note in if note.object as? String == request.id { takePendingFocus() } }
        .onChange(of: focused) { _, value in keyboard?.noteSoftFocus(region, value) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-card-" + request.id)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: icon).font(.caption.weight(.semibold)).foregroundStyle(theme.attentionColor)
            Text(session.map { model.view.agentName($0) } ?? "Agent").font(.callout.weight(.semibold)).foregroundStyle(theme.textColor).lineLimit(1)
            Text("·").foregroundStyle(theme.secondaryTextColor)
            Text(card.title).font(.callout).foregroundStyle(theme.secondaryTextColor).lineLimit(1).help(card.title)
            if card.bypassSandbox {
                Text("Unsandboxed").font(.caption2.weight(.semibold)).foregroundStyle(theme.attentionColor)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(theme.attentionColor.opacity(0.14), in: Capsule())
            }
            Spacer(minLength: 4)
            if showViewAgent {
                Button { openTerminal() } label: {
                    HStack(spacing: 3) { Text("View agent"); Image(systemName: "arrow.right").font(.caption2) }.font(.caption)
                }
                .buttonStyle(.link).help("Show this agent's live session panel")
            }
        }
    }
    private var icon: String {
        switch card.kind {
        case "execute": return "terminal"
        case "edit": return "square.and.pencil"
        case "read": return "doc.text"
        case "network": return "network"
        case "mcp": return "puzzlepiece.extension"
        case "plan": return "list.bullet.clipboard"
        case "question": return "questionmark.bubble"
        default: return "checkmark.shield"
        }
    }

    // MARK: What it's about

    @ViewBuilder private var subject: some View {
        if let command = card.command { RequestText(text: command, mono: true) }
        if let folder = card.folder, folder != session?.workspace {
            line("folder", folder).help("The command runs in this folder")
        }
        if card.command == nil, let path = card.path { line("doc.text", shortened(path)).help(path) }
        if let target = card.target { line(card.kind == "network" ? "network" : "puzzlepiece.extension", target) }
        if !card.changes.isEmpty { RequestText(text: "", changes: card.changes.map { change in
            var change = change
            change.path = shortened(change.path); change.movedTo = change.movedTo.map(shortened)
            return change
        }, mono: true) }
        if let detail = card.detail { RequestText(text: detail, mono: card.kind != "plan") }
    }
    private func line(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).font(.caption).foregroundStyle(theme.secondaryTextColor)
            Text(text).font(.system(.caption, design: .monospaced)).foregroundStyle(theme.textColor).textSelection(.enabled).lineLimit(3)
        }
    }
    /// A path inside the agent's folder as it's written there.
    private func shortened(_ path: String) -> String {
        guard let root = session?.workspace, !root.isEmpty, path.hasPrefix(root + "/") else { return path }
        return String(path.dropFirst(root.count + 1))
    }

    // MARK: Approving

    private var options: some View {
        VStack(alignment: .leading, spacing: 6) {
            ChoiceFlow(spacing: 8) {
                ForEach(Array(card.options.enumerated()), id: \.element.id) { index, option in
                    optionButton(option).controlSize(.small).disabled(busy).help(option.note.map(LedgerMarkdown.plainInline) ?? "")
                        .modifier(ChoiceHighlight(on: isCurrent(.option(index))))
                        .accessibilityIdentifier("approval-option-" + option.id)
                }
                if card.supportsRuleBuilder {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showRuleBuilder.toggle()
                            if showRuleBuilder, rulePattern.isEmpty, let first = card.suggestions.first { select(first) }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Allow similar")
                            Image(systemName: showRuleBuilder ? "chevron.up" : "chevron.down").font(.caption2)
                        }
                    }
                    .dimLightButton(theme).controlSize(.small).disabled(busy)
                }
                if sending { ProgressView().controlSize(.mini) }
            }
            // What a click saves is read before it, not found in a tooltip.
            ForEach(card.options.filter { $0.note != nil }) { option in
                (Text(option.label + ": ").fontWeight(.medium) + Text(LedgerMarkdown.attributedInline(option.note ?? "")))
                    .font(.caption).foregroundStyle(theme.secondaryTextColor).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    @ViewBuilder private func optionButton(_ option: AgentRequestCard.Option) -> some View {
        switch option.style {
        case "primary": Button(option.label) { submit(option.response) }.attentionProminent(theme)
        case "destructive": Button(option.label, role: .destructive) { submit(option.response) }.dimLightButton(theme)
        default: Button(option.label) { submit(option.response) }.dimLightButton(theme)
        }
    }

    // MARK: Questions

    private var questions: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(card.questions.enumerated()), id: \.offset) { index, question in
                VStack(alignment: .leading, spacing: 5) {
                    Text(LedgerMarkdown.attributedInline(question.text)).font(.callout.weight(.medium)).foregroundStyle(theme.textColor)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(question.choices.enumerated()), id: \.offset) { choice, _ in choiceRow(index, choice) }
                    }
                    if let shown = preview(of: question) { RequestText(text: shown, mono: true) }
                    if !card.inTerminal, !question.onlyChoices { ownAnswer(question) }
                }
            }
            if !card.inTerminal, !answersAtOnce || !card.options.isEmpty {
                HStack(spacing: 8) {
                    if !answersAtOnce {
                        Button(card.questions.count > 1 ? "Send answers" : "Send answer") { sendAnswers() }
                            .attentionProminent(theme).controlSize(.small).disabled(busy || card.response(answers: answers) == nil)
                            .modifier(ChoiceHighlight(on: isCurrent(.submit))).accessibilityIdentifier("approval-send-answers")
                    }
                    ForEach(Array(card.options.enumerated()), id: \.element.id) { index, option in
                        optionButton(option).controlSize(.small).disabled(busy).help(option.note ?? "")
                            .modifier(ChoiceHighlight(on: isCurrent(.option(index)))).accessibilityIdentifier("approval-option-" + option.id)
                    }
                    if sending { ProgressView().controlSize(.mini) }
                }
            } else if sending { ProgressView().controlSize(.mini) }
        }
    }
    private func choiceRow(_ index: Int, _ choice: Int) -> some View {
        let question = card.questions[index], item = question.choices[choice], on = picked[question.id]?.contains(choice) == true
        return Button { pick(index, choice) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if !card.inTerminal {
                    Image(systemName: question.multiple ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                        .font(.caption).foregroundStyle(on ? Color.accentColor : theme.secondaryTextColor)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.label).font(.callout).foregroundStyle(theme.textColor)
                    if !item.detail.isEmpty { Text(item.detail).font(.caption).foregroundStyle(theme.secondaryTextColor) }
                }
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(ChoiceButtonStyle(selected: on)).disabled(busy || card.inTerminal)
        .modifier(ChoiceHighlight(on: isCurrent(.choice(question: index, choice))))
        .accessibilityAddTraits(on ? .isSelected : []).accessibilityIdentifier("approval-choice")
    }
    private func preview(of question: AgentRequestCard.Question) -> String? {
        (picked[question.id] ?? []).sorted().last.flatMap { question.choices.indices.contains($0) ? question.choices[$0].preview : nil }
    }
    private func ownAnswer(_ question: AgentRequestCard.Question) -> some View {
        let text = Binding(get: { typed[question.id] ?? "" }, set: { typed[question.id] = $0 })
        let prompt = question.placeholder ?? (question.choices.isEmpty ? "Your answer" : "Another answer")
        return HStack(spacing: 6) {
            Group {
                if question.secret { SecureField(prompt, text: text) } else { TextField(prompt, text: text, axis: .vertical).lineLimit(1...(question.prefill == nil ? 4 : 12)) }
            }
            .textFieldStyle(.roundedBorder).font(.callout).disabled(busy)
            .onSubmit { sendAnswers() }
            .accessibilityIdentifier("approval-own-answer")
            if answersAtOnce {
                Button("Send") { sendAnswers() }.dimLightButton(theme).controlSize(.small)
                    .disabled(busy || (typed[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
    private func pick(_ index: Int, _ choice: Int) {
        let question = card.questions[index]
        if question.multiple { picked[question.id, default: []].formSymmetricDifference([choice]) }
        else { picked[question.id] = [choice]; typed[question.id] = nil }
        if answersAtOnce { sendAnswers() }
    }
    private func sendAnswers() {
        guard let response = card.response(answers: answers) else { return }
        submit(response)
    }

    // MARK: Keyboard

    private func takePendingFocus() {
        guard keyboard?.pendingAttention == request.id else { return }
        keyboard?.pendingAttention = nil
        stop = 0
        DispatchQueue.main.async { focused = true }
    }
    private func move(_ step: Int) -> KeyPress.Result {
        // An arrow key in the answer's text field moves its cursor.
        guard focused, !stops.isEmpty else { return .ignored }
        stop = (stop + step + stops.count) % stops.count
        return .handled
    }
    private func activate() -> KeyPress.Result {
        guard focused, !busy, stops.indices.contains(stop) else { return .ignored }
        switch stops[stop] {
        case .terminal: openTerminal()
        case .option(let index): submit(card.options[index].response)
        case .choice(let question, let choice):
            pick(question, choice)
            if !card.questions[question].multiple, !answersAtOnce, let next = stops.firstIndex(where: { if case .choice(let q, _) = $0 { return q > question } else { return $0 == .submit } }) { stop = next }
        case .submit: sendAnswers()
        }
        return .handled
    }

    // MARK: Answering

    private func openTerminal() { model.ui.openConversation(request.sessionID) }
    private func submit(_ response: Object) {
        guard !busy else { return }
        sending = true; errorMessage = nil
        Task {
            do { try await model.answer(request, response: response); sent = true }
            catch { errorMessage = error.localizedDescription }
            sending = false
        }
    }

    // MARK: Antigravity's rules

    @ViewBuilder
    private func ruleBuilder(_ info: AgentRequestCard) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(spacing: 10) {
                Text("Scope")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.secondaryTextColor)
                Picker("Scope", selection: $scope) {
                    ForEach(RuleScope.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 210)
                Spacer(minLength: 0)
            }

            if !info.suggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(info.suggestions, id: \.id) { suggestion in
                            let selected = rulePattern == suggestion.pattern && rulePatterns == suggestion.patterns
                            Button {
                                select(suggestion)
                            } label: {
                                Text(suggestion.label)
                                    .font(.caption)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(selected ? Color.accentColor.opacity(0.18) : theme.surfaceColor, in: Capsule())
                                    .overlay(Capsule().strokeBorder(selected ? Color.accentColor : theme.borderColor))
                                    .foregroundStyle(selected ? theme.textColor : theme.secondaryTextColor)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let rulePatterns {
                ForEach(rulePatterns, id: \.self) { pattern in
                    Text(pattern).font(.caption.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(theme.surfaceColor, in: RoundedRectangle(cornerRadius: 5))
                }
            } else {
                HStack(spacing: 6) {
                    TextField("command(git status)", text: $rulePattern)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .accessibilityIdentifier("approval-rule-field")
                    Image(systemName: validRule ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(validRule ? theme.successColor : theme.secondaryTextColor)
                }
            }

            if let warning = info.chainedWarning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(theme.attentionColor)
            }

            if scope == .forever {
                Text("Applies immediately to running Antigravity sessions and mirrors to ~/.gemini/antigravity-cli/settings.json.")
                    .font(.caption2)
                    .foregroundStyle(theme.secondaryTextColor)
            }

            HStack(spacing: 8) {
                Button(scope == .forever ? "Approve & Save Forever" : "Approve for Session") {
                    let decision = scope == .forever ? "allow_forever" : "allow_session"
                    if let rulePatterns { submit(["decision": decision, "rules": rulePatterns]) }
                    else { submit(["decision": decision, "rule": rulePattern]) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(busy || !validRule)

                Button("Cancel") {
                    withAnimation(.easeInOut(duration: 0.15)) { showRuleBuilder = false }
                }
                .controlSize(.small)
                .disabled(busy)
            }
        }
        .padding(.top, 2)
    }
}

/// The choice the arrow keys are on.
struct ChoiceHighlight: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        content.padding(2).background(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: on ? 2 : 0))
    }
}

/// A command, a file's changes or other text of a request: its first lines, and the rest on a click.
private struct RequestText: View {
    let text: String
    var changes: [AgentRequestCard.Change] = []
    var mono = false
    @State private var expanded = false
    @Environment(\.workspaceTheme) private var theme
    private static let limit = 12

    private struct Row { var text: String; var role: Role; enum Role { case plain, file, added, removed, note } }
    private var rows: [Row] {
        guard !changes.isEmpty else { return text.components(separatedBy: "\n").map { Row(text: $0, role: .plain) } }
        return changes.flatMap { change -> [Row] in
            let lines = change.diff.components(separatedBy: "\n").filter { !$0.isEmpty }
            let mark = ["add": " (new)", "delete": " (deleted)", "replace": " (replaces the whole file)"][change.kind] ?? ""
            return [Row(text: change.path + (change.movedTo.map { " → " + $0 } ?? "") + mark, role: .file)] + lines.map { line in
                Row(text: line, role: line.hasPrefix("+") ? .added : line.hasPrefix("-") ? .removed : line.hasPrefix("@@") ? .note : .plain)
            }
        }
    }
    var body: some View {
        let rows = rows, hidden = rows.count - Self.limit
        VStack(alignment: .leading, spacing: 4) {
            Text(styled(expanded || hidden <= 2 ? rows : Array(rows.prefix(Self.limit))))
                .font(mono ? .system(.caption, design: .monospaced) : .callout)
                .foregroundStyle(theme.textColor).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if hidden > 2 {
                Button(expanded ? "Show less" : "Show all \(rows.count) lines" + (changes.count > 1 ? " in \(changes.count) files" : "")) { expanded.toggle() }.buttonStyle(.link).font(.caption)
                    .accessibilityIdentifier("approval-show-all")
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(theme.surfaceColor.opacity(0.9), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor))
    }
    private func styled(_ rows: [Row]) -> AttributedString {
        var result = AttributedString()
        for (index, row) in rows.enumerated() {
            var line = AttributedString((index > 0 ? "\n" : "") + row.text)
            switch row.role {
            case .plain: break
            case .file: line.font = .system(.caption, design: .monospaced).weight(.semibold)
            case .added: line.foregroundColor = theme.successColor
            case .removed: line.foregroundColor = theme.dangerColor
            case .note: line.foregroundColor = theme.secondaryTextColor
            }
            result += line
        }
        return result
    }
}

/// An agent's requests above its terminal or feed. The left pane has the ones that can be answered in
/// ymux, so they're one line here, and the whole card only for an agent no page there lists.
struct AgentRequestsBar: View {
    @LiveModel var model: any WorkspaceHost
    let session: Session
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        let requests = model.view.attention.filter { $0.sessionID == session.id }
        if !requests.isEmpty {
            let place = model.view.requestPlace(session)
            let elsewhere = place == .panel ? [] : requests.filter(\.isAnsweredInCard)
            if !elsewhere.isEmpty { strip(elsewhere, place: place == .needsYou ? "Needs you" : "the discussion"); Divider() }
            // One that only the terminal can answer is on screen right below.
            ForEach(requests.filter { $0.card.map { place == .panel && !$0.inTerminal } ?? true }) { request in
                AttentionView(model: model, request: request, region: .agent).padding(10)
                Divider()
            }
        }
    }
    private func strip(_ requests: [Attention], place: String) -> some View {
        let questions = requests.allSatisfy { !($0.card?.questions.isEmpty ?? true) }
        // Codex can ask and go on: nothing waits then, and its terminal has stopped showing the question by now.
        let goesOn = !requests.contains(where: \.holdsAgent)
        let what = goesOn ? "Question for you" : questions ? "Waiting for your answer" : "Waiting for approval"
        return HStack(spacing: 6) {
            Image(systemName: questions ? "questionmark.bubble" : "checkmark.shield").font(.caption.weight(.semibold)).foregroundStyle(theme.attentionColor)
            Text(what + " in " + place + (goesOn || session.usesNativeFeed ? "" : " or here")).font(.callout.weight(.medium)).foregroundStyle(theme.textColor).lineLimit(1)
            if requests.count > 1 { Text("(\(requests.count))").font(.callout).foregroundStyle(theme.secondaryTextColor) }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(theme.attentionColor.opacity(0.12))
        .accessibilityElement(children: .combine).accessibilityIdentifier("feed-approval-strip")
    }
}
