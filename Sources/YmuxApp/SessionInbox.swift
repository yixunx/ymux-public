import SwiftUI
import YmuxCore

extension WorkspaceView {
    func sessionInbox(_ id: String) -> [SupervisorUpdate] {
        (state.supervisorUpdates ?? []).filter { $0.managerID == id && inboxUpdateIsActionable($0) }.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
        }
    }
}

struct SessionInbox: View {
    @ObservedHost var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let sessionID: String
    @State private var visibleCount = 50
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        let messages = model.view.sessionInbox(sessionID)
        VStack(alignment: .leading, spacing: 12) {
            Text("Inbox").font(.title2.bold())
            Text("Messages waiting for this session to acknowledge. Viewing them here keeps them in its inbox.")
                .font(.caption).foregroundStyle(.secondary)
            if messages.contains(where: { $0.kind == "Message" && $0.delivery == "pending" }), let hold = model.idleMailHold(sessionID) {
                Label("Unread messages are held: " + hold, systemImage: "pause.circle").font(.caption).foregroundStyle(.secondary)
            }
            if messages.isEmpty {
                ContentUnavailableView("Inbox is empty", systemImage: "tray", description: Text("New messages for this session will appear here."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(messages.prefix(visibleCount))) { message in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(message.isUserOrigin ? "You" : workspaceView.state.sessions.first { $0.id == message.sourceID }?.title ?? "Previous session").font(.headline)
                                    Spacer()
                                    Text(message.createdAt, format: .dateTime.month().day().hour().minute()).font(.caption2).foregroundStyle(.secondary)
                                }
                                Text(message.kind).font(.caption).foregroundStyle(.secondary)
                                if message.isHumanFeedback, let data = message.detail.data(using: .utf8),
                                   let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                                    Text(payload["goal_title"] as? String ?? "Goal").font(.subheadline.bold())
                                    Text(payload["action"] as? String ?? "").font(.callout).foregroundStyle(.secondary)
                                    Text(payload["reply"] as? String ?? "Marked complete").font(.callout)
                                } else { Text(message.detail).font(.callout) }
                                if let goalID = message.goalID, workspaceView.state.goals?.contains(where: { $0.id == goalID && $0.status != "done" && !workspaceView.goalIsEffectivelyActive($0) }) == true {
                                    Label("Held until the goal and its ancestors resume", systemImage: "moon").font(.caption).foregroundStyle(.secondary)
                                } else if message.delivery == "delivered" {
                                    Label("Delivered in a turn; the agent hasn't acknowledged it", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
                                }
                            }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(14)
                                .background(theme.surfaceColor, in: RoundedRectangle(cornerRadius: 8))
                        }
                        if messages.count > visibleCount { Button("Show more messages") { visibleCount += 50 } }
                    }
                }
            }
        }.padding(17).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
