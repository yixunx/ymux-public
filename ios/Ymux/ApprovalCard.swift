import SwiftUI
import YmuxProtocol

/// What an agent asks, in its goal's Needs you: an approval or questions, answered here, or one that only
/// the agent's terminal on the Mac takes.
struct PhoneApprovalCard: View {
    let model: AppModel
    let approval: HostAPI.PendingApproval
    @State private var sending = false
    /// The answer was taken; the Mac takes the card away once the agent confirms it.
    @State private var sent = false
    @State private var error: String?
    @State private var showSimilar = false
    @State private var selectedPattern = ""
    @State private var patterns: [String]?
    @State private var forever = false
    @State private var picked: [String: Set<Int>] = [:]
    @State private var typed: [String: String] = [:]

    private var busy: Bool { sending || sent }
    private var questions: [HostAPI.PendingApproval.Question] { approval.questions ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: icon).foregroundStyle(.orange)
                (Text(approval.agentName).fontWeight(.semibold) + Text(" · " + approval.title).foregroundColor(.secondary))
                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if approval.bypassSandbox == true {
                    Text("Unsandboxed").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
                        .padding(.horizontal, 6).padding(.vertical, 3).background(.orange.opacity(0.14), in: Capsule())
                        .fixedSize()
                }
            }
            subject
            if let reason = approval.reason, !reason.isEmpty { Text(reason).font(.caption).foregroundStyle(.secondary) }
            ForEach(questions) { question in questionView(question) }
            if approval.inTerminal == true {
                Text("Answer this one in the agent's terminal on your Mac.").font(.caption).foregroundStyle(.secondary)
            } else if questions.isEmpty { options } else {
                ChoiceFlow(spacing: 8) {
                    Button(questions.count > 1 ? "Send answers" : "Send answer") { if let answers { respond { await model.answerRequest(attentionID: approval.id, answers: answers) } } }
                        .buttonStyle(.borderedProminent).disabled(busy || answers == nil).accessibilityIdentifier("phone-approval-send")
                    ForEach(approval.options) { option in
                        Button(option.label) { decide(option.id) }.buttonStyle(.bordered).disabled(busy).accessibilityIdentifier("phone-approval-option-" + option.id)
                    }
                    if sending { ProgressView().controlSize(.small) }
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("phone-approval-" + approval.id)
        .onAppear { for question in questions where typed[question.id] == nil { typed[question.id] = question.prefill } }
    }

    private var icon: String {
        switch approval.kind {
        case "execute": return "terminal"
        case "edit": return "square.and.pencil"
        case "read": return "doc.text"
        case "network": return "network"
        case "mcp": return "puzzlepiece.extension"
        case "plan": return "list.bullet.clipboard"
        case "question": return "questionmark.bubble"
        default: return questions.isEmpty ? "checkmark.shield" : "questionmark.bubble"
        }
    }

    // The host also sends the target and (without a detail) file names as text for old clients.
    private var detail: String {
        var text = approval.detail
        if let target = approval.target {
            if text == target { return "" }
            if text.hasPrefix(target + "\n") { text.removeFirst(target.count + 1) }
        }
        if text == approval.changes?.map(\.path).joined(separator: "\n") { return "" }
        return text
    }

    @ViewBuilder private var subject: some View {
        if let command = approval.command, !command.isEmpty { RequestText(command) }
        if let folder = approval.folder { Label(folder, systemImage: "folder").font(.caption.monospaced()).foregroundStyle(.secondary) }
        if let path = approval.path, !path.isEmpty { Label(path, systemImage: "doc.text").font(.caption.monospaced()) }
        if let target = approval.target {
            Label(target, systemImage: approval.kind == "network" ? "network" : "puzzlepiece.extension").font(.caption.monospaced())
        }
        if let changes = approval.changes, !changes.isEmpty { RequestText("", changes: changes) }
        if !detail.isEmpty { RequestText(detail, mono: approval.kind != "plan") }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            ChoiceFlow(spacing: 8) {
                ForEach(approval.options) { option in
                    if option.style == "primary" { Button(option.label) { decide(option.id) }.buttonStyle(.borderedProminent) }
                    else { Button(option.label, role: option.style == "destructive" ? .destructive : nil) { decide(option.id) }.buttonStyle(.bordered) }
                }
                if approval.supportsRuleBuilder == true, let first = approval.suggestions?.first {
                    Button(showSimilar ? "Hide rules" : "Allow similar") {
                        showSimilar.toggle()
                        if selectedPattern.isEmpty { select(first) }
                    }
                    .buttonStyle(.bordered)
                }
                if sending { ProgressView().controlSize(.small) }
            }
            .disabled(busy)
            ForEach(approval.options.filter { $0.note != nil }) { option in
                (Text(option.label + ": ").fontWeight(.medium) + Text(MarkdownText.attributed(option.note ?? ""))).font(.caption).foregroundStyle(.secondary)
            }
            if showSimilar, let suggestions = approval.suggestions, !suggestions.isEmpty { rules(suggestions) }
        }
    }
    private func select(_ suggestion: HostAPI.PendingApproval.RuleSuggestion) {
        selectedPattern = suggestion.pattern
        patterns = suggestion.patterns?.isEmpty == false ? suggestion.patterns : nil
    }

    private func rules(_ suggestions: [HostAPI.PendingApproval.RuleSuggestion]) -> some View {
        let valid = patterns?.allSatisfy(AgyRuleSyntax.isValid) ?? AgyRuleSyntax.isValid(selectedPattern)
        return VStack(alignment: .leading, spacing: 10) {
            Divider()
            Picker("Scope", selection: $forever) {
                Text("This session").tag(false)
                Text("Forever").tag(true)
            }
            .pickerStyle(.segmented)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(suggestions) { suggestion in
                        let selected = suggestion.pattern == selectedPattern && suggestion.patterns == patterns
                        Button(suggestion.label) { select(suggestion) }
                            .font(.caption.weight(.medium)).buttonStyle(.borderless)
                            .padding(.horizontal, 9).padding(.vertical, 7)
                            .background(Color.accentColor.opacity(selected ? 0.14 : 0), in: Capsule())
                            .overlay(Capsule().strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.4)))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            if let patterns {
                ForEach(patterns, id: \.self) { pattern in
                    Text(pattern).font(.caption.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(7).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 6))
                }
            } else {
                HStack {
                    TextField("command(git status)", text: $selectedPattern, axis: .vertical)
                        .textFieldStyle(.roundedBorder).font(.callout.monospaced())
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("phone-approval-rule-field")
                    Image(systemName: valid ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(valid ? Color.green : .secondary)
                }
            }
            if let warning = approval.chainedWarning {
                Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
            }
            if forever {
                Text("Applies immediately to running Antigravity sessions and mirrors to ~/.gemini/antigravity-cli/settings.json.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ChoiceFlow(spacing: 8) {
                Button(forever ? "Approve & Save Forever" : "Approve for Session") {
                    decide(forever ? "allow_forever" : "allow_session", rule: patterns == nil ? selectedPattern : nil, rules: patterns)
                }
                .buttonStyle(.borderedProminent).disabled(!valid)
                Button("Cancel") { showSimilar = false }.buttonStyle(.bordered)
            }
        }.disabled(busy)
    }

    private func questionView(_ question: HostAPI.PendingApproval.Question) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(MarkdownText.attributed(question.text)).font(.callout.weight(.medium))
            ForEach(Array(question.choices.enumerated()), id: \.offset) { index, choice in
                let on = picked[question.id]?.contains(index) == true
                Button {
                    if question.multiple { picked[question.id, default: []].formSymmetricDifference([index]) }
                    else { picked[question.id] = [index]; typed[question.id] = nil }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if approval.inTerminal != true {
                            Image(systemName: question.multiple ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle")).foregroundStyle(on ? Color.accentColor : .secondary)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(choice.label).font(.callout).foregroundStyle(Color.primary)
                            if let detail = choice.detail { Text(detail).font(.caption).foregroundStyle(Color.secondary) }
                        }
                        .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 36).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).disabled(busy || approval.inTerminal == true)
                .accessibilityAddTraits(on ? .isSelected : []).accessibilityIdentifier("phone-approval-choice")
            }
            if let index = picked[question.id]?.max(), question.choices.indices.contains(index),
               let preview = question.choices[index].preview {
                RequestText(preview, mono: true)
            }
            if approval.inTerminal != true, question.onlyChoices != true {
                let text = Binding(get: { typed[question.id] ?? "" }, set: { typed[question.id] = $0 })
                let prompt = question.placeholder ?? (question.choices.isEmpty ? "Your answer" : "Another answer")
                Group {
                    if question.secret { SecureField(prompt, text: text) } else { TextField(prompt, text: text, axis: .vertical).lineLimit(1...(question.prefill == nil ? 4 : 12)) }
                }
                .textFieldStyle(.roundedBorder).disabled(busy).accessibilityIdentifier("phone-approval-own-answer")
            }
        }
    }
    /// One or more answers per question; nil until every question has one.
    private var answers: [String: [String]]? {
        var result: [String: [String]] = [:]
        for question in questions {
            let own = (typed[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen = (picked[question.id] ?? []).sorted().filter { question.choices.indices.contains($0) }.map { question.choices[$0].label }
            let given = own.isEmpty ? chosen : question.multiple ? chosen + [own] : [own]
            guard !given.isEmpty else { return nil }
            result[question.id] = given
        }
        return result
    }

    private func decide(_ decision: String, rule: String? = nil, rules: [String]? = nil) {
        respond { await model.answerApproval(attentionID: approval.id, decision: decision, rule: rule, rules: rules) }
    }
    private func respond(_ send: @escaping () async -> String?) {
        guard !busy else { return }
        sending = true; error = nil
        Task {
            error = await send()
            sent = error == nil; sending = false
        }
    }
}

/// A command, a diff or other text of a request: its first lines, and the rest on a tap.
private struct RequestText: View {
    let text: String
    let changes: [HostAPI.PendingApproval.Change]
    let mono: Bool
    @State private var expanded = false
    init(_ text: String, changes: [HostAPI.PendingApproval.Change] = [], mono: Bool = true) {
        self.text = text; self.changes = changes; self.mono = mono
    }
    private static let limit = 12

    private struct Row { var text: String; var role: Role; enum Role { case plain, file, added, removed, note } }
    private var rows: [Row] {
        guard !changes.isEmpty else { return text.components(separatedBy: "\n").map { Row(text: $0, role: .plain) } }
        return changes.flatMap { change -> [Row] in
            let lines = change.diff.components(separatedBy: "\n").filter { !$0.isEmpty }
            let mark = ["add": " (new)", "delete": " (deleted)", "replace": " (replaces the whole file)"][change.kind] ?? ""
            return [Row(text: change.path + mark, role: .file)] + lines.map { line in
                Row(text: line, role: line.hasPrefix("+") ? .added : line.hasPrefix("-") ? .removed : line.hasPrefix("@@") ? .note : .plain)
            }
        }
    }
    var body: some View {
        let rows = rows, hidden = rows.count - Self.limit
        VStack(alignment: .leading, spacing: 4) {
            Text(styled(expanded || hidden <= 2 ? rows : Array(rows.prefix(Self.limit))))
                .font(mono ? .system(.caption, design: .monospaced) : .callout)
                .foregroundStyle(.primary).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if hidden > 2 {
                Button(expanded ? "Show less" : "Show all \(rows.count) lines" + (changes.count > 1 ? " in \(changes.count) files" : "")) { expanded.toggle() }.buttonStyle(.borderless).font(.caption)
                    .accessibilityIdentifier("approval-show-all")
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 6))
    }
    private func styled(_ rows: [Row]) -> AttributedString {
        var result = AttributedString()
        for (index, row) in rows.enumerated() {
            var line = AttributedString((index > 0 ? "\n" : "") + row.text)
            switch row.role {
            case .plain: break
            case .file: line.font = .system(.caption, design: .monospaced).weight(.semibold)
            case .added: line.foregroundColor = .green
            case .removed: line.foregroundColor = .red
            case .note: line.foregroundColor = .secondary
            }
            result += line
        }
        return result
    }
}
