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
    @State private var picked: [String: Set<Int>] = [:]
    @State private var typed: [String: String] = [:]

    private var busy: Bool { sending || sent }
    private var questions: [HostAPI.PendingApproval.Question] { approval.questions ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: questions.isEmpty ? "checkmark.shield.fill" : "questionmark.bubble.fill").foregroundStyle(.orange)
                Text(approval.agentName).font(.subheadline.weight(.semibold))
                Text("·").foregroundStyle(.secondary)
                Text(approval.title).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 0)
            }
            subject
            if approval.bypassSandbox == true {
                Label("Runs outside sandbox", systemImage: "exclamationmark.triangle").font(.caption2).foregroundStyle(.orange)
            }
            if let reason = approval.reason, !reason.isEmpty { Text(reason).font(.caption).foregroundStyle(.secondary) }
            ForEach(questions) { question in questionView(question) }
            if approval.inTerminal == true {
                Text("Answer this one in the agent's terminal on your Mac.").font(.caption).foregroundStyle(.secondary)
            } else if questions.isEmpty { options } else {
                HStack(spacing: 8) {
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
    }

    @ViewBuilder private var subject: some View {
        if let command = approval.command, !command.isEmpty { RequestText(command) }
        if let folder = approval.folder { Label(folder, systemImage: "folder").font(.caption.monospaced()).foregroundStyle(.secondary) }
        if approval.command == nil, let path = approval.path, !path.isEmpty { RequestText(path) }
        if let changes = approval.changes {
            ForEach(Array(changes.enumerated()), id: \.offset) { _, change in
                RequestText(change.diff, title: change.path + (["add": " (new)", "delete": " (deleted)", "replace": " (replaces the whole file)"][change.kind] ?? ""), diff: true)
            }
        } else if !approval.detail.isEmpty { RequestText(approval.detail, mono: approval.kind != "plan") }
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
                        if selectedPattern.isEmpty { selectedPattern = first.pattern }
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
    private func rules(_ suggestions: [HostAPI.PendingApproval.RuleSuggestion]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Rule", selection: $selectedPattern) {
                ForEach(suggestions) { Text("\($0.label): \($0.pattern)").tag($0.pattern) }
            }
            .pickerStyle(.menu)
            if let warning = approval.chainedWarning { Text(warning).font(.caption2).foregroundStyle(.orange) }
            HStack(spacing: 8) {
                Button("This session") { decide("allow_session", rule: selectedPattern) }.buttonStyle(.bordered)
                Button("Forever") { decide("allow_forever", rule: selectedPattern) }.buttonStyle(.borderedProminent)
            }
            .disabled(busy || selectedPattern.isEmpty)
        }
        .padding(.top, 4)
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
            if approval.inTerminal != true {
                let text = Binding(get: { typed[question.id] ?? "" }, set: { typed[question.id] = $0 })
                let prompt = question.choices.isEmpty ? "Your answer" : "Another answer"
                Group {
                    if question.secret { SecureField(prompt, text: text) } else { TextField(prompt, text: text, axis: .vertical).lineLimit(1...4) }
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

    private func decide(_ decision: String, rule: String? = nil) {
        respond { await model.answerApproval(attentionID: approval.id, decision: decision, rule: rule) }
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
    var title: String?
    var diff = false
    var mono = true
    @State private var expanded = false
    init(_ text: String, title: String? = nil, diff: Bool = false, mono: Bool = true) { self.text = text; self.title = title; self.diff = diff; self.mono = mono }

    var body: some View {
        let lines = text.components(separatedBy: "\n"), hidden = lines.count - 12
        VStack(alignment: .leading, spacing: 4) {
            if let title { Text(title).font(.caption.monospaced().weight(.semibold)) }
            Text(styled(expanded || hidden <= 2 ? lines : Array(lines.prefix(12)))).font(mono ? .system(.caption, design: .monospaced) : .callout).textSelection(.enabled)
            if hidden > 2 { Button(expanded ? "Show less" : "Show all \(lines.count) lines") { expanded.toggle() }.font(.caption).buttonStyle(.borderless) }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 6))
    }
    private func styled(_ lines: [String]) -> AttributedString {
        var result = AttributedString()
        for (index, text) in lines.enumerated() {
            var line = AttributedString((index > 0 ? "\n" : "") + text)
            if diff, text.hasPrefix("+") { line.foregroundColor = .green } else if diff, text.hasPrefix("-") { line.foregroundColor = .red }
            result += line
        }
        return result
    }
}
