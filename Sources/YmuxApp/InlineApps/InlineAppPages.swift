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
    /// does, or the reply to the open request the app answers (#484); the reply box keeps what the
    /// user was typing.
    static func goal(_ model: any WorkspaceHost, goalID: String, entries: [GoalLedgerEntry], artifact: GoalArtifact? = nil) -> InlineAppPage? {
        var apps = InlineAppMarkup.apps(entries, surface: .goal(goalID))
        if let artifact, let block = artifact.appBlock, let snapshot = block.snapshot, InlineApp.snapshot(snapshot, belongsTo: .goal(goalID)) {
            let ref = InlineApp.Ref(goalID: goalID, artifactID: artifact.id)
            apps[ref.key] = (ref, block)
        }
        guard !apps.isEmpty else { return nil }
        return InlineAppPage(host: model as? InlineAppHost, hostName: (model as? RemoteHost)?.config.name, apps: apps, theme: theme(model),
                             send: { text, block in
                                 // An app that answers an open request (#484) replies to it, as a fixed answer's tap does.
                                 if let request = model.inlineAppRequest(goalID, block: block) {
                                     return try model.answerHumanAction(goalID, action: request, text: text, requestID: UUID().uuidString)
                                 }
                                 let typing = model.goalLedgerDraft(goalID)
                                 try model.postGoalLedgerReply(goalID, text: text)
                                 if !typing.text.isEmpty { model.stageGoalLedgerDraft(goalID, draft: typing); NotificationCenter.default.post(name: .composerReload, object: goalID) }
                             },
                             compose: { text in
                                 var draft = model.goalLedgerDraft(goalID)
                                 draft.text += (draft.text.isEmpty ? "" : "\n\n") + text
                                 model.stageGoalLedgerDraft(goalID, draft: draft)
                                 NotificationCenter.default.post(name: .composerReload, object: goalID)
                             },
                             request: { model.inlineAppRequest(goalID, block: $0) })
    }
    /// The goal manager's or quick chat's discussion, including quick chats on a remote host.
    static func session(_ model: any WorkspaceHost, surface: InlineApp.Surface, entries: [GoalLedgerEntry], draftKey: String, send: @escaping (String) async throws -> Void) -> InlineAppPage? {
        let apps = InlineAppMarkup.apps(entries, surface: surface)
        guard !apps.isEmpty else { return nil }
        return InlineAppPage(host: model as? InlineAppHost, hostName: (model as? RemoteHost)?.config.name, apps: apps, theme: theme(model), send: { text, _ in try await send(text) }, compose: { text in
            let draft = UserDefaults.standard.string(forKey: draftKey) ?? ""
            UserDefaults.standard.set(draft + (draft.isEmpty ? "" : "\n\n") + text, forKey: draftKey)
            NotificationCenter.default.post(name: .composerReload, object: draftKey)
        })
    }
}
