import SwiftUI
import YmuxCore

/// A review's own page (#309): the review page of one guide, in the middle column like a
/// goal's page. It reads the goal from its own host, so a remote goal's review follows that
/// host's changes without the window observing it.
struct NextReviewItemPage: View {
    @LiveModel var model: any WorkspaceHost
    let goalID: String
    let guideID: String
    var body: some View {
        if let goal = model.view.state.goals?.first(where: { $0.id == goalID }), goal.reviewGuides?.contains(where: { $0.id == guideID }) == true {
            NextReviewPage(model: model, goal: goal, guideID: guideID)
        } else {
            ContentUnavailableView("Review unavailable", systemImage: "list.bullet.rectangle", description: Text("This review was deleted or is no longer available."))
        }
    }
}

/// Marking a review done and bringing it back (#309), from its row, its page and the goal's menu.
@MainActor enum ReviewActions {
    static func setDone(_ model: any WorkspaceHost, _ guideID: String, _ done: Bool) {
        do { try model.setReviewGuideRemoved(guideID, done) } catch { model.ui.errorMessage = error.localizedDescription }
    }
    /// Hides a review from the sidebar or shows it there again (#323), from its row, its page,
    /// the Goal menu and the goal's Reviews tab.
    static func setHidden(_ model: any WorkspaceHost, _ guideID: String, _ hidden: Bool) {
        do { try model.setReviewGuideHidden(guideID, hidden) } catch { model.ui.errorMessage = error.localizedDescription }
    }
    /// The Reviews tab's switch (#323): on lists the review in the sidebar again, whether it
    /// was hidden or marked done; off hides it.
    static func setListed(_ model: any WorkspaceHost, _ guide: ReviewGuide, _ listed: Bool) {
        if !listed { setHidden(model, guide.id, true); return }
        if guide.hiddenAt != nil { setHidden(model, guide.id, false) }
        if guide.removedAt != nil { setDone(model, guide.id, false) }
    }
    /// Asks for the review's new name in a sheet (#320).
    static func rename(_ model: any WorkspaceHost, goalID: String, guideID: String) {
        guard let goal = model.view.state.goals?.first(where: { $0.id == goalID }) else { return }
        NextGoalSheets.shared.present(.renameReview, goal, host: model, guideID: guideID)
    }
    /// Back to the lead's title, or the automatic name (#320).
    static func resetName(_ model: any WorkspaceHost, _ guideID: String) {
        do { try model.renameReviewGuide(guideID, to: nil) } catch { model.ui.errorMessage = error.localizedDescription }
    }
    /// The goal's reviews marked done, for its menu's Bring Back.
    static func done(_ model: any WorkspaceHost, goalID: String) -> [ReviewGuide] {
        (model.view.state.goals?.first { $0.id == goalID }?.orderedReviewGuides ?? []).filter { $0.removedAt != nil }
    }
}

/// A review's row under its goal (#309): its name (#320), and the unread dot when an
/// agent replied in one of its threads or the lead saved a version since you last looked.
/// The goal's own row has a dot only for its discussion. The row is at its goal's own outline
/// level (`OutlineItem`) and has no icon: its name starts under the goal's title (#319), smaller
/// and gray, so the goals stand out (#312); unread, it's bold in the normal color, and so is a
/// selected one's. The dot is in the goals' status column.
struct SidebarReviewRow: View, Equatable {
    @Environment(\.workspaceTheme) private var theme
    let review: SidebarReview
    var selected = false
    nonisolated static func == (a: Self, b: Self) -> Bool { a.review == b.review && a.selected == b.selected }
    private var title: String { (review.pullRequest.map { "PR #\($0) · " } ?? "") + review.title }
    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.callout).foregroundStyle(review.unseen || selected ? AnyShapeStyle(.primary) : AnyShapeStyle(theme.secondaryTextColor))
                .fontWeight(review.unseen ? .semibold : nil).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            if review.unseen {
                SidebarStatusMark(mark: Circle().fill(theme.unreadColor).frame(width: 8, height: 8))
                    .help("New replies or a new guide version you haven't looked at yet")
            }
        }
        .padding(.leading, NextGoalRow.titleInset)
        // The name in full, then the checkout and branch it reviews (its name before #320).
        .help(title + "\n" + review.checkout + "\n" + review.worktree)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Review " + title)
        .accessibilityValue(review.unseen ? "Unread" : "")
    }
}

/// A review row's context menu (#309).
struct ReviewRowMenu: View {
    let model: any WorkspaceHost
    let review: SidebarReview
    /// Marks it done; the sidebar moves the selection to its goal if it was on the review.
    let markDone: () -> Void
    /// Hides it (#323); the selection moves as for done.
    let hide: () -> Void
    let showGoal: () -> Void
    var body: some View {
        Button("Mark as Done") { markDone() }
        ReviewHideItem(model: model, hidden: false, hide: hide)
        if review.unseen { Button("Mark as Read") { model.markReviewGuideSeen(review.id) } }
        Divider()
        ReviewRenameItems(model: model, goalID: review.goalID, guideID: review.id, renamed: review.renamed)
        Divider()
        Button("Show Goal") { showGoal() }
    }
}

/// Rename… and Reset Name for a review (#320), in its row's menu and the Goal menu's place on
/// its page. A remote host from before #320 can't keep a name, so Rename… is off there and
/// the menu says why.
struct ReviewRenameItems: View {
    let model: any WorkspaceHost
    let goalID: String
    let guideID: String
    let renamed: Bool
    var body: some View {
        let unavailable = model.reviewRenameUnavailable
        Button("Rename…") { ReviewActions.rename(model, goalID: goalID, guideID: guideID) }.disabled(unavailable != nil)
        if let unavailable { Text(unavailable) }
        else if renamed { Button("Reset Name") { ReviewActions.resetName(model, guideID) } }
    }
}

/// Hide from Sidebar, or Show in Sidebar for a hidden review (#323). A remote host from before
/// #323 can't hide reviews, so the item is off there and the menu says why.
struct ReviewHideItem: View {
    let model: any WorkspaceHost
    let hidden: Bool
    let hide: () -> Void
    var body: some View {
        let unavailable = model.reviewHideUnavailable
        Button(hidden ? "Show in Sidebar" : "Hide from Sidebar") { hide() }.disabled(unavailable != nil)
        if let unavailable { Text(unavailable) }
    }
}
