import SwiftUI
import YmuxCore

/// A request about a call that an agent's permission system denied (#477): the exact text that
/// Allow sends in the user's name, and the buttons. A remote host sends it itself.
struct DeniedCallView: View {
    let model: any WorkspaceHost
    let goalID: String
    let request: DeniedCallRequest
    let decline: (String) -> Void
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.inboxBackdrop) private var backdrop

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let text = request.text {
                caption("Allow sends this to \(request.agent) as your message:")
                Text(verbatim: text)
                    .font(.system(size: 12, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(theme.textColor.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor))
                    .accessibilityIdentifier("denied-call-text")
                caption("Allow Similar Too adds: “\(DeniedCall.similarLine)”")
            } else if let reason = request.terminalOnly {
                Text(reason).font(.callout).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("denied-call-terminal-only")
            }
            if let status { status.accessibilityIdentifier("denied-call-status") }
            if request.text != nil, !request.link.isUnderWay, let blocker { Text(blocker).font(.callout).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("denied-call-blocker") }
            ChoiceFlow(spacing: 6) {
                if let text = request.text {
                    button("Allow", "denied-call-allow", help: "Sends \(request.agent) the text above as your message, once its turn has ended") { allow(text, similar: false) }
                    button("Allow Similar Too", "denied-call-allow-similar", help: "Also allows similar commands from now on, in this conversation of this agent only") { allow(text + "\n" + DeniedCall.similarLine, similar: true) }
                }
                if request.text == nil || request.link.delivery == .unconfirmed {
                    button("Open Terminal", "denied-call-terminal", help: "Shows \(request.agent)’s terminal") { model.ui.openConversation(request.sessionID) }
                }
                button("Don’t Allow", "denied-call-decline", help: "Tells the lead not to do it") { decline("Don’t do this. I’m not allowing it.") }
            }
            .buttonStyle(ChoiceButtonStyle())
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("denied-call")
    }
    private var blocker: String? { model.deniedCallBlocker }
    /// How sending the user's permission goes.
    private var status: AnyView? {
        switch request.link.delivery {
        case .waiting: AnyView(progress("Waiting for \(request.agent)’s turn to end…"))
        case .sending: AnyView(progress("Sending…"))
        case .failed: AnyView(problem("Not sent. "))
        case .unconfirmed: AnyView(problem(""))
        case nil: nil
        }
    }
    private func progress(_ text: String) -> some View {
        HStack(spacing: 6) { ProgressView().controlSize(.small); Text(text).font(.callout) }
    }
    private func problem(_ prefix: String) -> some View {
        Text(prefix + (request.link.problem ?? "")).font(.callout).foregroundStyle(theme.dangerColor).fixedSize(horizontal: false, vertical: true)
    }
    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(backdrop.map { theme.inboxInk(.secondaryText, over: $0) } ?? theme.secondaryTextColor).fixedSize(horizontal: false, vertical: true)
    }
    private func button(_ title: String, _ id: String, help: String, act: @escaping () -> Void) -> some View {
        Button(title, action: act).disabled(id.hasPrefix("denied-call-allow") && (request.link.isUnderWay || blocker != nil)).help(help).accessibilityIdentifier(id)
    }
    private func allow(_ text: String, similar: Bool) {
        model.ui.perform { try await model.allowDeniedCall(goalID, call: request.call.id, similar: similar, shown: text) }
    }
}
