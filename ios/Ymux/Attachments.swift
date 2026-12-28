import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import YmuxProtocol

/// An image waiting in a composer: PNG bytes as the host will store them, and a thumbnail.
struct PendingImage: Identifiable, Equatable {
    let id = UUID()
    let png: Data
    let thumbnail: UIImage
    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

/// Turns a picked or pasted image into what a reply carries: PNG, as the Mac stores a
/// pasted image, upright, and small enough that the whole reply fits in one message to
/// the Mac (`HostAPI.Attachment.maximumTotalBytes`). A screenshot keeps its pixels; a
/// large photo is scaled down until its PNG fits the space left.
enum PhoneImages {
    /// The longest side kept as is: a Pro Max screenshot is 2868 pixels tall.
    static let longestSide: CGFloat = 3000
    /// No single image takes more than this, so a reply can carry a few.
    static let perImage = 6 * 1024 * 1024
    static let maximumCount = 6

    enum Failure: LocalizedError, Equatable {
        case unreadable, full
        var errorDescription: String? {
            switch self {
            case .unreadable: "That image couldn't be read."
            case .full: "That's as many images as one reply can carry. Send this one first."
            }
        }
    }

    /// Adds an image to a composer's, or says why it can't.
    static func add(_ data: Data, to images: inout [PendingImage]) throws {
        guard images.count < maximumCount else { throw Failure.full }
        images.append(try pending(data, used: images.reduce(0) { $0 + $1.png.count }))
    }

    /// `used` is what the reply's other images already take.
    static func pending(_ data: Data, used: Int) throws -> PendingImage {
        guard let image = UIImage(data: data) else { throw Failure.unreadable }
        return try pending(image, used: used)
    }
    static func pending(_ image: UIImage, used: Int) throws -> PendingImage {
        let budget = min(perImage, HostAPI.Attachment.maximumTotalBytes - used)
        guard budget >= 256 * 1024 else { throw Failure.full }
        let png = try png(image, budget: budget)
        return PendingImage(png: png, thumbnail: render(image, longest: 160).image)
    }

    static func png(_ image: UIImage, budget: Int) throws -> Data {
        var longest = min(longestSide, max(image.size.width * image.scale, image.size.height * image.scale))
        for _ in 0..<6 {
            guard let data = render(image, longest: longest).png else { throw Failure.unreadable }
            if data.count <= budget { return data }
            // PNG size grows roughly with the pixel count.
            longest *= max(0.3, min(0.9, (Double(budget) / Double(data.count)).squareRoot() * 0.95))
        }
        throw Failure.full
    }

    /// Draws the image upright at scale 1, its longest side at most `longest` pixels.
    private static func render(_ image: UIImage, longest: CGFloat) -> (image: UIImage, png: Data?) {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let factor = min(1, longest / max(pixels.width, pixels.height, 1))
        let size = CGSize(width: max(1, (pixels.width * factor).rounded()), height: max(1, (pixels.height * factor).rounded()))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let png = renderer.pngData { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return (UIImage(data: png) ?? image, png)
    }
}

/// The composer's images: thumbnails with a remove button, a button that pastes an image
/// when the clipboard has one, and any error. `PasteButton` reads the clipboard without
/// iOS asking for permission, because the user tapped it.
struct AttachmentStrip: View {
    @Binding var images: [PendingImage]
    @Binding var error: String?
    /// Offer to paste only while composing, so a picture copied long ago doesn't hang around.
    let composing: Bool
    @State private var clipboardHasImage = UIPasteboard.general.hasImages
    /// The clipboard's `changeCount` when its image was last pasted, so the same picture isn't offered again.
    @State private var pastedChange: Int?

    var body: some View {
        let paste = composing && clipboardHasImage && pastedChange != UIPasteboard.general.changeCount && images.count < PhoneImages.maximumCount
        // A stack that's always there, empty or not, so it keeps watching the clipboard.
        VStack(alignment: .leading, spacing: 0) { if !images.isEmpty || paste || error != nil {
            VStack(alignment: .leading, spacing: 6) {
                if let error { Text(error).font(.caption).foregroundStyle(.orange).accessibilityIdentifier("attachmentError") }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(images) { image in
                            Image(uiImage: image.thumbnail).resizable().scaledToFill().frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .topTrailing) {
                                    Button { images.removeAll { $0.id == image.id } } label: {
                                        Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                                    }.offset(x: 6, y: -6).accessibilityLabel("Remove image")
                                }
                                .accessibilityElement(children: .contain).accessibilityIdentifier("attachedImage")
                        }
                        if paste {
                            PasteButton(supportedContentTypes: [.image]) { providers in
                                Task { @MainActor in pastedChange = UIPasteboard.general.changeCount; await add(providers) }
                            }
                                .labelStyle(.titleAndIcon).buttonBorderShape(.capsule).controlSize(.small)
                                .accessibilityIdentifier("pasteImage")
                        }
                    }.padding(.top, 6).padding(.trailing, 6)
                }
            }
        } }
            .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in clipboardHasImage = UIPasteboard.general.hasImages }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in clipboardHasImage = UIPasteboard.general.hasImages }
            .onChange(of: composing) { clipboardHasImage = UIPasteboard.general.hasImages }
    }

    @MainActor private func add(_ providers: [NSItemProvider]) async {
        for provider in providers {
            guard let data = await Self.data(provider) else { error = PhoneImages.Failure.unreadable.localizedDescription; continue }
            do { try PhoneImages.add(data, to: &images); error = nil } catch { self.error = error.localizedDescription }
        }
    }
    private static func data(_ provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in continuation.resume(returning: data) }
        }
    }
}

/// Opens the photo library and adds the chosen images to the composer.
struct AttachPhotoButton: View {
    @Binding var images: [PendingImage]
    @Binding var error: String?
    @State private var picked: [PhotosPickerItem] = []

    var body: some View {
        PhotosPicker(selection: $picked, maxSelectionCount: max(1, PhoneImages.maximumCount - images.count), matching: .images) {
            Image(systemName: "photo.on.rectangle.angled").font(.title3)
        }
        .disabled(images.count >= PhoneImages.maximumCount)
        .accessibilityLabel("Attach photos").accessibilityIdentifier("attachPhoto")
        .onChange(of: picked) {
            let items = picked
            guard !items.isEmpty else { return }
            picked = []
            Task { @MainActor in
                for item in items {
                    guard let data = try? await item.loadTransferable(type: Data.self) else { error = PhoneImages.Failure.unreadable.localizedDescription; continue }
                    do { try PhoneImages.add(data, to: &images); error = nil } catch { self.error = error.localizedDescription }
                }
            }
        }
    }
}

/// The goal page's More menu, as in the Mac's goal menu, for an open top-level goal: Move to
/// Group (#373), with the Mac's groups, and Move to Background and Move out of Background
/// (#279), each when the Mac supports it. Its subgoals follow it. Any goal with agents also gets
/// Agents first (#397), so the list opens without scrolling up to the row above the discussion.
/// Copy Link is available wherever the menu already appears, even while a move is queued.
struct GoalBackgroundMenu: View {
    let model: AppModel
    let goalID: String
    /// Opens the goal's Agents list (#397).
    var openAgents: () -> Void = {}
    private static func summary(_ model: AppModel, _ goalID: String) -> HostAPI.GoalSummary? {
        model.goals.first(where: { $0.id == goalID }) ?? model.details[goalID]?.summary
    }
    /// Whether the goal page shows the menu at all.
    static func shown(_ model: AppModel, _ goalID: String) -> Bool { goal(model, goalID) != nil || hasAgents(model, goalID) }
    /// Whether the goal has agents to list (#396), as the Agents row above its discussion.
    static func hasAgents(_ model: AppModel, _ goalID: String) -> Bool {
        guard model.supports(.sessionPrompt), let agents = summary(model, goalID)?.agents else { return false }
        return !agents.isEmpty
    }
    /// The open top-level goal the menu is for, when the Mac supports one of its items; nil hides the menu.
    static func goal(_ model: AppModel, _ goalID: String) -> HostAPI.GoalSummary? {
        guard model.supports(.goalBackground) || groups(model) != nil, let goal = summary(model, goalID),
              goal.parentID == nil, goal.status != "done" else { return nil }
        return goal
    }
    /// The Mac's groups for Move to Group (#373), when it has any; groups are made and named on the Mac.
    static func groups(_ model: AppModel) -> [HostAPI.GoalGroupInfo]? {
        guard model.supports(.goalGroups), let groups = model.groups, !groups.isEmpty else { return nil }
        return groups
    }
    var body: some View {
        if Self.shown(model, goalID) {
            let goal = Self.goal(model, goalID)
            let waiting = model.queue.contains {
                switch $0 { case .setBackground(let p): p.goalID == goalID; case .setGroup(let p): p.goalID == goalID; default: false }
            }
            let background = goal?.background == true
            Menu {
                if Self.hasAgents(model, goalID) {
                    Button("Agents", systemImage: "person.2") { openAgents() }.accessibilityIdentifier("menuAgents")
                }
                Button("Copy Link", systemImage: "link") {
                    if let current = Self.summary(model, goalID) {
                        UIPasteboard.general.string = GoalReference.markdownLink(title: current.title, id: current.id)
                    }
                }.accessibilityIdentifier("copyGoalLink")
                if goal != nil { Divider() }
                if let goal, let groups = Self.groups(model) {
                    Menu {
                        ForEach(groups) { group in
                            Button { Task { await model.setGroup(goalID, group.id) } } label: {
                                if goal.groupID == group.id { Label(group.name, systemImage: "checkmark") } else { Text(group.name) }
                            }.disabled(goal.groupID == group.id).accessibilityIdentifier("moveTo-" + group.name)
                        }
                        if goal.groupID != nil {
                            Divider()
                            Button("Remove from Group", systemImage: "minus.circle") { Task { await model.setGroup(goalID, nil) } }.accessibilityIdentifier("removeFromGroup")
                        }
                    } label: { Label("Move to Group", systemImage: "folder") }
                    .accessibilityIdentifier("moveToGroup")
                    .disabled(waiting)
                }
                if goal != nil, model.supports(.goalBackground) {
                    Button(background ? "Move out of Background" : "Move to Background", systemImage: "rectangle.stack") {
                        Task { await model.setBackground(goalID, !background) }
                    }.accessibilityIdentifier(background ? "moveOutOfBackground" : "moveToBackground").disabled(waiting)
                }
            } label: { Label("More", systemImage: BarSymbol.more) }
            .accessibilityIdentifier("goalMore")
        }
    }
}

/// The Mac's Mark as Done and Reopen, in the goal page's navigation bar. Like the Mac's
/// button, one tap does it; Reopen undoes it. When the goal's lead or workers are still
/// running, it first asks, as the Mac does (#269): Let Them Finish, Stop Them Too or Cancel.
/// Shown only when the Mac supports it. While the change waits to be sent, the button waits too.
///
/// On iOS 26 it's the page's primary action, as Done is in Apple's apps (#288): its own glass
/// capsule on the trailing edge, apart from More (GoalView puts a fixed space between them),
/// and Mark as Done is tinted (`.glassProminent`). Reopen stays plain glass.
struct GoalStatusButton: View {
    let model: AppModel
    let goalID: String
    @State private var checking = false
    @State private var question: Question?
    struct Question: Identifiable { let title: String; let agents: [HostAPI.RunningAgent]; let id = UUID() }
    var body: some View {
        if model.supports(.goalSetStatus), let goal = model.goals.first(where: { $0.id == goalID }) ?? model.details[goalID]?.summary {
            let waiting = model.queue.contains { if case .setStatus(let p) = $0 { p.goalID == goalID } else { false } }
            Group {
                // Words, not the Mac's icons: the navigation bar shows only the icon, and a bare
                // check mark doesn't say what it does.
                if goal.status == "done" {
                    Button("Reopen") { Task { await model.setStatus(goalID, "active") } }.accessibilityIdentifier("reopenGoal")
                } else {
                    Button("Mark as Done") { Task { await markDone(goal.title) } }.modifier(PrimaryBarAction()).accessibilityIdentifier("markGoalDone")
                }
            }
            .disabled(waiting || checking)
            .sheet(item: $question) { question in
                FinishGoalSheet(title: question.title, agents: question.agents) { stop in Task { await model.markDone(goalID, stopAgents: stop) } }
            }
        }
    }
    /// Asks the Mac what's running; with nothing running (or an older Mac, or offline) it
    /// marks the goal done at once, as before.
    private func markDone(_ title: String) async {
        checking = true
        let agents = await model.runningAgents(goalID)
        checking = false
        if let agents, !agents.isEmpty { question = Question(title: title, agents: agents) } else { await model.setStatus(goalID, "done") }
    }
}

/// The symbol of a navigation bar's ⋯ menu. iOS 26 draws a glass circle round bar items, so
/// the symbol has no circle of its own (HIG, Toolbars); earlier systems keep the circled one
/// their own apps used.
enum BarSymbol {
    static var more: String { if #available(iOS 26, *) { "ellipsis" } else { "ellipsis.circle" } }
}

/// A navigation bar's primary action on iOS 26: tinted Liquid Glass (HIG, Toolbars: "Use the
/// `.prominent` style for key actions such as Done"). Earlier systems keep the plain bar button.
private struct PrimaryBarAction: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) { content.buttonStyle(.glassProminent) } else { content }
    }
}

/// Mark as Done while the goal's agents are running (#269), as the Mac's sheet: who is
/// running and doing what, and the choice. The list is what the Mac said when you tapped;
/// Stop Them Too stops what is running when it arrives.
struct FinishGoalSheet: View {
    let title: String
    let agents: [HostAPI.RunningAgent]
    let finish: (_ stopAgents: Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Agents are still running on “\(title)”").font(.headline)
                    Text("Marking the goal done doesn't stop them unless you choose Stop Them Too.")
                }
                Section {
                    ForEach(agents) { agent in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.title.isEmpty ? "Untitled agent" : agent.title).lineLimit(1)
                            Text(agent.role + " · " + agent.activity).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("runningAgent-" + agent.title)
                    }
                } footer: {
                    Text("Results from agents that finish later are kept, but nothing acts on them unless you reopen the goal.")
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    Button { finish(false); dismiss() } label: { Text("Let Them Finish").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("letThemFinish")
                    Button(role: .destructive) { finish(true); dismiss() } label: { Text("Stop Them Too").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered).controlSize(.large).accessibilityIdentifier("stopThemToo")
                }
                .padding(.horizontal).padding(.bottom, 8).background(.bar)
            }
            .navigationTitle("Mark as Done")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.accessibilityIdentifier("cancelFinish") } }
        }
        // Large: at medium height only two or three agents showed above the buttons.
        .presentationDetents([.large])
    }
}
