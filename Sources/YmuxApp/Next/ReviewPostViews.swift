import SwiftUI
import YmuxCore

/// Posting a review's comments to its pull request (#452), per review: what the step list's
/// To post panel shows while ymux reads the pull request, posts, or after it did.
enum ReviewPostState: Equatable {
    case checking
    case posting(Int)
    case posted(count: Int, url: String?, found: Bool)
    case failed(String)
    var busy: Bool { self == .checking || { if case .posting = self { true } else { false } }() }
}

/// A plan waiting for the reviewer's confirmation, as the sheet shows it.
struct ShownReviewPostPlan: Identifiable, Equatable {
    var plan: ReviewPostPlan
    var id: String { plan.guideID + "|" + plan.marker + "|" + plan.commit }
}

/// The step list's To post panel (#452), below the steps so it stays in view: how many
/// comments wait to be posted and where they go, Proofread (the lead suggests corrections in
/// each comment's thread) and Post… (a confirmation, then one GitHub review). Hidden when
/// nothing waits and nothing was just posted.
struct ReviewPostPanel: View {
    @Environment(\.workspaceTheme) private var theme
    let count: Int
    /// Comments the lead was asked to proofread and hasn't answered yet.
    let proofreading: Int
    let pullRequest: String?
    let state: ReviewPostState?
    let sendingProofread: Bool
    /// Why this host can't post or proofread (a remote host from before #452, or offline).
    let unavailable: String?
    let proofread: () -> Void
    let post: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if count > 0 {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "tray.and.arrow.up").foregroundStyle(.secondary).frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(count == 1 ? "1 comment to post" : "\(count) comments to post").font(.callout.weight(.semibold))
                        Text(pullRequest.map { "On \($0)" } ?? "No pull request found yet").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
            statusLine
            if count > 0 { buttons }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var statusLine: some View {
        switch state {
        case .checking?: progress("Reading the pull request…")
        case .posting(let n)?: progress(n == 1 ? "Posting 1 comment…" : "Posting \(n) comments…")
        case .posted(let n, let url, let found)?:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.successColor).frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(found ? "Already on GitHub; marked posted" : n == 1 ? "Posted 1 comment" : "Posted \(n) comments").font(.caption)
                    if let url, let link = URL(string: url) {
                        Button("View the review ↗") { LocalLinks.open(link) }.buttonStyle(.link).font(.caption).foregroundStyle(theme.linkColor).help(url)
                    }
                }
                Spacer(minLength: 0)
                dismissButton
            }
        case .failed(let message)?:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.attentionColor).frame(width: 16)
                Text(message).font(.caption).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Spacer(minLength: 0)
                dismissButton
            }
        case nil:
            if sendingProofread { progress("Asking the lead…") }
            else if proofreading > 0 { progress(proofreading == count ? "The lead is checking them…" : "The lead is checking \(proofreading)…") }
        }
    }
    private var dismissButton: some View {
        Button(action: dismiss) { Image(systemName: "xmark").font(.caption2.weight(.semibold)).foregroundStyle(.secondary) }
            .buttonStyle(.borderless).help("Dismiss").accessibilityLabel("Dismiss")
    }
    private func progress(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini).frame(width: 16)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var buttons: some View {
        let busy = state?.busy == true
        let proofreadButton = Button(action: proofread) {
            Label(proofreading > 0 ? "Checking…" : "Proofread", systemImage: "text.badge.checkmark").frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(unavailable != nil || busy || sendingProofread || proofreading > 0)
        .help(unavailable ?? (proofreading > 0 ? "The lead's suggestions come in each comment's thread" : "Ask the lead to check every comment to post and suggest corrections in its thread. Your comments stay as you wrote them until you edit them."))
        let postButton = Button(action: post) {
            Label("Post…", systemImage: "paperplane").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).tint(theme.accentColor)
        .disabled(unavailable != nil || busy)
        .help(unavailable ?? "Post them to the pull request as one review with your GitHub login. You see what goes where first.")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { proofreadButton; postButton }
            VStack(spacing: 6) { proofreadButton; postButton }
        }
        .controlSize(.small)
    }
}

/// What Post will send, for the reviewer to confirm (#452): the pull request, the login, and
/// each comment's text and place, those that go in the review's body marked with why.
struct ReviewPostSheet: View {
    @Environment(\.workspaceTheme) private var theme
    let plan: ReviewPostPlan
    let post: () -> Void
    let cancel: () -> Void

    var body: some View {
        let n = plan.items.count
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(n == 1 ? "Post 1 comment to \(plan.label)?" : "Post \(n) comments to \(plan.label)?").font(.title3.weight(.semibold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(plan.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(theme.attentionColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(plan.items) { item in row(item) }
                }
                .padding(20)
            }
            Divider()
            HStack(spacing: 10) {
                Text("Only these comments are posted; replies in their threads stay in ymux.").font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(n == 1 ? "Post Comment" : "Post \(n) Comments", action: post)
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(theme.accentColor)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 620)
        .frame(minHeight: 320, idealHeight: idealHeight, maxHeight: 760)
    }

    /// Tall enough for the comments it lists, so one comment isn't a mostly empty sheet.
    private var idealHeight: CGFloat {
        let text = plan.items.reduce(0) { $0 + min(6, $1.text.count / 70 + 1 + ($1.note == nil ? 0 : 1)) }
        return min(760, 190 + CGFloat(plan.items.count) * 62 + CGFloat(text) * 21 + CGFloat(plan.warnings.count) * 34)
    }

    private var subtitle: String {
        var parts: [String] = []
        parts.append(plan.login.map { "As @\($0)" } ?? "With this host's gh login")
        let lines = plan.lineCount, body = plan.bodyCount
        var review = "one review"
        if lines > 0 { review += " with \(lines) line comment\(lines == 1 ? "" : "s")" }
        if body > 0 { review += (lines > 0 ? " and " : " with ") + "\(body) in its body" }
        parts.append(review)
        parts.append("on commit \(plan.commit.prefix(7))")
        return parts.joined(separator: " · ")
    }

    private func row(_ item: ReviewPostItem) -> some View {
        let onLine = item.path != nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: onLine ? "text.line.first.and.arrowtriangle.forward" : "text.alignleft").foregroundStyle(.secondary).frame(width: 16)
                Text(item.target ?? "Review body").font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if !onLine || item.note != nil { Text(item.location).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            if let note = item.note {
                Label(note, systemImage: onLine ? "arrow.down.right" : "arrow.turn.down.right").font(.caption)
                    .foregroundStyle(onLine ? Color.secondary : theme.attentionColor).fixedSize(horizontal: false, vertical: true)
            }
            Text(item.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 22)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.1)))
        .accessibilityElement(children: .combine)
    }
}
