import Foundation
import YmuxCore
import YmuxProtocol
import YmuxInlineApps

/// The three discussions that show inline apps (#356) and where each one's Send goes.
extension InlineAppPage {
    private static func theme(_ model: any WorkspaceHost) -> InlineAppTheme {
        InlineAppTheme(model.view.state.settings.workspaceTheme, fontSize: model.view.state.settings.discussionTextSize)
    }
    /// A goal's discussion: Send posts the user's reply there, which reaches the lead as any reply
    /// does; the reply box keeps what the user was typing.
    static func goal(_ model: any WorkspaceHost, goalID: String, entries: [GoalLedgerEntry]) -> InlineAppPage? {
        let apps = InlineAppMarkup.apps(entries, surface: .goal(goalID))
        guard !apps.isEmpty else { return nil }
        return InlineAppPage(host: model as? InlineAppHost, hostName: (model as? RemoteHost)?.config.name, apps: apps, theme: theme(model),
                             send: { text in
                                 let typing = model.goalLedgerDraft(goalID)
                                 try model.postGoalLedgerReply(goalID, text: text)
                                 if !typing.text.isEmpty { model.stageGoalLedgerDraft(goalID, draft: typing); NotificationCenter.default.post(name: .composerReload, object: goalID) }
                             },
                             compose: { text in
                                 var draft = model.goalLedgerDraft(goalID)
                                 draft.text += (draft.text.isEmpty ? "" : "\n\n") + text
                                 model.stageGoalLedgerDraft(goalID, draft: draft)
                                 NotificationCenter.default.post(name: .composerReload, object: goalID)
                             })
    }
    /// The goal manager's or quick chat's discussion, on this Mac.
    static func session(_ model: any WorkspaceHost, surface: InlineApp.Surface, entries: [GoalLedgerEntry], draftKey: String, send: @escaping (String) async throws -> Void) -> InlineAppPage? {
        let apps = InlineAppMarkup.apps(entries, surface: surface)
        guard !apps.isEmpty else { return nil }
        return InlineAppPage(host: model as? InlineAppHost, hostName: nil, apps: apps, theme: theme(model), send: send, compose: { text in
            let draft = UserDefaults.standard.string(forKey: draftKey) ?? ""
            UserDefaults.standard.set(draft + (draft.isEmpty ? "" : "\n\n") + text, forKey: draftKey)
            NotificationCenter.default.post(name: .composerReload, object: draftKey)
        })
    }
}
