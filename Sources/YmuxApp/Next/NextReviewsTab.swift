import SwiftUI
import YmuxCore

/// A goal's Reviews tab (#323): every review in the goal's presentation order,
/// each with a switch for whether it's listed in the sidebar. Hidden reviews and ones marked
/// done stay here, so one can be put away (not ready yet, or read and kept for reference) and
/// brought back. The goal has the tab only while it has reviews. Laid out like the Artifacts tab.
struct NextReviewsPage: View {
    @Environment(\.workspaceTheme) private var theme
    @LiveModel var model: any WorkspaceHost
    @State private var drag = ReviewDrag()
    let goal: Goal
    var body: some View {
        let guides = goal.orderedReviewGuides
        let drag = guides.count > 1 && model.reviewReorderUnavailable == nil ? self.drag : nil
        let scope = ReviewDrag.Scope(host: model, goalID: goal.id)
        if guides.isEmpty {
            ContentUnavailableView("No reviews", systemImage: "list.bullet.rectangle", description: Text("Guided reviews the lead writes for this goal appear here."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(goal.status == "done"
                         ? "This goal is done, so the sidebar lists none of its reviews."
                         : "Switch a review off to hide it from the sidebar. It stays here, also when the lead saves a new version or replies, until you switch it on.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 6)
                    ForEach(guides) { guide in
                        ReviewListRow(model: model, guide: guide, unseen: goal.reviewUnseenAt(guide) != nil,
                                      drag: drag,
                                      source: .init(scope: scope, goal: goal, guideID: guide.id, listedOnly: false))
                            .padding(.horizontal, 20).padding(.vertical, 6)
                            .overlay {
                                if let drag { ReviewDropRegion(drag: drag, scope: scope, guideID: guide.id).padding(.horizontal, 20) }
                            }
                        Divider().padding(.leading, 48)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
            }
        }
    }
}

/// One review in the Reviews tab (#323): its name, checkout and versions, the unread dot,
/// the sidebar switch and its menu.
private struct ReviewListRow: View {
    @Environment(\.workspaceTheme) private var theme
    let model: any WorkspaceHost
    let guide: ReviewGuide
    let unseen: Bool
    let drag: ReviewDrag?
    let source: ReviewDrag.Source
    private var name: String { (guide.pullRequest.map { "PR #\($0.number) · " } ?? "") + guide.name }
    var body: some View {
        let unavailable = model.reviewHideUnavailable
        HStack(alignment: .center, spacing: 12) {
            Button { open() } label: { details.contentShape(Rectangle()) }.buttonStyle(.plain)
                .help("Open this review")
            Toggle(isOn: Binding(get: { guide.isListed }, set: { ReviewActions.setListed(model, guide, $0) })) {
                Text("In sidebar").font(.callout).foregroundStyle(.secondary)
            }
            .toggleStyle(.switch).controlSize(.small).fixedSize()
            // Bringing back one marked done works on any host; hiding needs one that has it.
            .disabled(unavailable != nil && guide.isListed)
            .help(unavailable != nil && guide.isListed ? unavailable! : guide.isListed ? "Listed under its goal in the sidebar; switch off to hide it there" : "Not in the sidebar; switch on to list it under its goal again")
            .accessibilityLabel("Show \(name) in the sidebar")
            Menu { actions } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Open, hide, rename").accessibilityLabel("Review actions")
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .contextMenu { actions }
    }
    @ViewBuilder private var actions: some View {
        Button("Open") { open() }
        FinderReveal.button(FinderReveal.path(guide.worktree, remote: model.view.isRemote))
        Divider()
        if guide.removedAt != nil {
            Button("Bring Back") { ReviewActions.setDone(model, guide.id, false) }
        } else {
            ReviewHideItem(model: model, hidden: guide.hiddenAt != nil) { ReviewActions.setHidden(model, guide.id, guide.hiddenAt == nil) }
            Button("Mark as Done") { ReviewActions.setDone(model, guide.id, true) }
        }
        if unseen { Button("Mark as Read") { model.markReviewGuideSeen(guide.id) } }
        Divider()
        ReviewRenameItems(model: model, goalID: guide.goalID, guideID: guide.id, renamed: guide.userTitle != nil)
    }
    /// Opens the review's page as it is: one marked done or hidden stays so (`keepListing`).
    private func open() {
        NotificationCenter.default.post(name: .openReviewGuide, object: guide.id, userInfo: [ReviewLinks.keepListing: true])
    }
    private var details: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "list.bullet.rectangle").foregroundStyle(.secondary).frame(width: 18)
                .overlay {
                    if let drag {
                        ReviewDragHandle(drag: drag, source: source, title: name, reportError: { model.ui.errorMessage = $0 }, onClick: open)
                    }
                }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(name).font(.headline).lineLimit(1).truncationMode(.tail)
                    if unseen {
                        Circle().fill(theme.unreadColor).frame(width: 8, height: 8)
                            .help("New replies or a new guide version you haven't looked at yet")
                            .accessibilityLabel("Unread")
                    }
                }
                Text(guide.checkout).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(guide.worktree)
                Text(statusLine).font(.caption).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    /// The latest version and when it changed, then why it's off the sidebar.
    private var statusLine: String {
        var parts: [String] = []
        if let latest = guide.latest { parts.append("Version \(latest.number)") }
        parts.append("updated " + guide.updatedAt.formatted(date: .abbreviated, time: .shortened))
        if guide.removedAt != nil { parts.append("marked done") } else if guide.hiddenAt != nil { parts.append("hidden from the sidebar") }
        let text = parts.joined(separator: " · ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}
