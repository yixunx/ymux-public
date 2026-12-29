import SwiftUI
import YmuxCore
import YmuxProtocol

/// Provider-agnostic presentation model for structured approval cards in Needs you, Inbox,
/// Goal manager, Quick chat, and standalone sessions.
struct ApprovalCardModel {
    struct Option: Identifiable {
        let id: String
        let label: String
        let style: String // "primary" | "secondary" | "destructive"
    }

    let request: Attention
    let agentName: String
    let providerTitle: String
    let toolTitle: String
    let toolKind: String
    let command: String?
    let path: String?
    let mcpTarget: String?
    let bypassSandbox: Bool
    let reason: String?
    let supportsRuleBuilder: Bool
    let suggestions: [AgyApprovalRule.Suggestion]
    let chainedWarning: String?
    let options: [Option]

    init(request: Attention, session: Session?, view: WorkspaceView) {
        self.request = request
        self.agentName = session.map { view.agentName($0) } ?? "Agent"
        self.providerTitle = session?.provider.title ?? "Agent"
        let params = request.params
        let t = params["toolTitle"] as? String ?? ""
        self.toolTitle = t.isEmpty ? request.title : t
        self.toolKind = params["toolKind"] as? String ?? ""
        let cmd = params["command"] as? String ?? ""
        self.command = cmd.isEmpty ? nil : cmd
        let p = params["path"] as? String ?? ""
        self.path = p.isEmpty ? nil : p
        let server = params["mcpServer"] as? String ?? ""
        let mcpTool = params["mcpTool"] as? String ?? ""
        self.mcpTarget = server.isEmpty ? nil : (mcpTool.isEmpty ? server : "\(server) / \(mcpTool)")
        self.bypassSandbox = params["bypassSandbox"] as? Bool ?? false
        let r = params["reason"] as? String ?? ""
        self.reason = r.isEmpty ? nil : r
        self.supportsRuleBuilder = params["supportsRuleBuilder"] as? Bool ?? false
        let rawSuggestions = params["suggestions"] as? [Object] ?? []
        self.suggestions = rawSuggestions.compactMap { row in
            let id = row["id"] as? String ?? ""
            let label = row["label"] as? String ?? ""
            let pattern = row["pattern"] as? String ?? ""
            guard !pattern.isEmpty else { return nil }
            return AgyApprovalRule.Suggestion(id: id.isEmpty ? pattern : id, label: label.isEmpty ? pattern : label, pattern: pattern)
        }
        let warn = params["chainedWarning"] as? String ?? ""
        self.chainedWarning = warn.isEmpty ? nil : warn
        let rawOpts = params["options"] as? [Object] ?? []
        let parsedOpts = rawOpts.compactMap { row -> Option? in
            let id = row["id"] as? String ?? ""
            let label = row["label"] as? String ?? ""
            guard !id.isEmpty, !label.isEmpty else { return nil }
            return Option(id: id, label: label, style: row["style"] as? String ?? "secondary")
        }
        self.options = parsedOpts.isEmpty ? [
            Option(id: "allow_once", label: "Allow once", style: "primary"),
            Option(id: "deny", label: "Deny", style: "destructive")
        ] : parsedOpts
    }
}

/// Native structured approval card rendered directly in Goal Discussion Needs you, Inbox,
/// Goal manager, Quick chat, and standalone sessions.
struct ApprovalCardView: View {
    @LiveModel var model: any WorkspaceHost
    let request: Attention
    var showViewAgent: Bool = true
    @Environment(\.workspaceTheme) private var theme

    @State private var sending = false
    @State private var errorMessage: String?
    @State private var showRuleBuilder = false
    @State private var scope: RuleScope = .session
    @State private var rulePattern = ""

    private enum RuleScope: String, CaseIterable {
        case session = "This session"
        case forever = "Forever"
    }

    private var card: ApprovalCardModel {
        ApprovalCardModel(request: request, session: model.view.session(request.sessionID), view: model.view)
    }

    private var validRule: Bool { AgyApprovalRule.isValid(rulePattern) }

    var body: some View {
        let info = card
        VStack(alignment: .leading, spacing: 8) {
            // Header row: icon + agent name + tool title + unsandboxed badge + View agent link
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: iconName(info))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.attentionColor)
                Text(info.agentName)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(theme.textColor)
                    .lineLimit(1)
                Text("·")
                    .foregroundStyle(theme.secondaryTextColor)
                Text(info.toolTitle)
                    .font(.callout)
                    .foregroundStyle(theme.secondaryTextColor)
                    .lineLimit(1)
                if info.bypassSandbox {
                    Text("Unsandboxed")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.attentionColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(theme.attentionColor.opacity(0.14), in: Capsule())
                }
                Spacer(minLength: 4)
                if showViewAgent {
                    Button {
                        model.ui.openConversation(request.sessionID)
                    } label: {
                        HStack(spacing: 3) {
                            Text("View agent")
                            Image(systemName: "arrow.right")
                                .font(.caption2)
                        }
                        .font(.caption)
                    }
                    .buttonStyle(.link)
                    .help("Show this agent's live session panel")
                }
            }

            // Target detail block (command / file path / MCP tool)
            if let command = info.command {
                Text(command)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(theme.textColor)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(theme.surfaceColor.opacity(0.9), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor))
            } else if let path = info.path {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text").font(.caption).foregroundStyle(theme.secondaryTextColor)
                    Text(path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(theme.textColor)
                        .textSelection(.enabled)
                        .lineLimit(3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(theme.surfaceColor.opacity(0.9), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor))
            } else if let mcp = info.mcpTarget {
                HStack(spacing: 6) {
                    Image(systemName: "puzzlepiece.extension").font(.caption).foregroundStyle(theme.secondaryTextColor)
                    Text(mcp)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(theme.textColor)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(theme.surfaceColor.opacity(0.9), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor))
            }

            if let reason = info.reason {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(theme.secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Action buttons
            HStack(spacing: 8) {
                ForEach(info.options) { option in
                    if option.style == "primary" {
                        Button(option.label) { submit(decision: option.id) }
                            .attentionProminent(theme)
                            .controlSize(.small)
                            .disabled(sending)
                    } else if option.style == "destructive" {
                        Button(option.label, role: .destructive) { submit(decision: option.id) }
                            .dimLightButton(theme)
                            .controlSize(.small)
                            .disabled(sending)
                    } else {
                        Button(option.label) { submit(decision: option.id) }
                            .dimLightButton(theme)
                            .controlSize(.small)
                            .disabled(sending)
                    }
                }

                if info.supportsRuleBuilder {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showRuleBuilder.toggle()
                            if showRuleBuilder && rulePattern.isEmpty {
                                rulePattern = info.suggestions.first?.pattern ?? ""
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Allow similar")
                            Image(systemName: showRuleBuilder ? "chevron.up" : "chevron.down")
                                .font(.caption2)
                        }
                    }
                    .dimLightButton(theme)
                    .controlSize(.small)
                    .disabled(sending)
                }

                if sending {
                    ProgressView().controlSize(.mini)
                }
                Spacer(minLength: 0)
            }

            // Inline rule builder drawer
            if showRuleBuilder && info.supportsRuleBuilder {
                ruleBuilder(info)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(theme.dangerColor)
            }
        }
        .padding(10)
        .background(theme.backgroundColor.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.attentionColor.opacity(0.35)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-card-" + request.id)
    }

    @ViewBuilder
    private func ruleBuilder(_ info: ApprovalCardModel) -> some View {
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
                            let selected = rulePattern == suggestion.pattern
                            Button {
                                rulePattern = suggestion.pattern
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

            HStack(spacing: 6) {
                TextField("command(git status)", text: $rulePattern)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .accessibilityIdentifier("approval-rule-field")
                Image(systemName: validRule ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(validRule ? theme.successColor : theme.secondaryTextColor)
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
                    submit(decision: scope == .forever ? "allow_forever" : "allow_session", rule: rulePattern)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(sending || !validRule)

                Button("Cancel") {
                    withAnimation(.easeInOut(duration: 0.15)) { showRuleBuilder = false }
                }
                .controlSize(.small)
                .disabled(sending)
            }
        }
        .padding(.top, 2)
    }

    private func iconName(_ info: ApprovalCardModel) -> String {
        switch info.toolKind {
        case "execute": return "terminal"
        case "edit": return "square.and.pencil"
        case "read": return "doc.text"
        default: return "checkmark.shield"
        }
    }

    private func submit(decision: String, rule: String? = nil) {
        guard !sending else { return }
        sending = true
        errorMessage = nil
        var payload: Object = ["decision": decision]
        if let rule, !rule.isEmpty { payload["rule"] = rule }
        Task {
            do {
                try await model.answer(request, response: payload)
            } catch {
                errorMessage = error.localizedDescription
            }
            sending = false
        }
    }
}
