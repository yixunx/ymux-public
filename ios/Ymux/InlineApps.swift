import SwiftUI
import UIKit
import WebKit
import YmuxProtocol
import YmuxInlineApps

/// An agent's post with inline apps (#356): its Markdown as before, and each `ymux-app` block as
/// a link to its own pane. A host without the feature shows the block's title and why it can't run.
struct EntryBody: View {
    let entry: HostAPI.Entry
    let goalID: String
    let model: AppModel?
    var body: some View {
        if InlineApp.entryShowsApps(authorID: entry.authorID, kind: entry.kind), entry.deletedAt == nil, InlineApp.mayContainBlock(entry.markdown),
           case let segments = InlineApp.segments(entry.markdown), segments.contains(where: { if case .app = $0 { true } else { false } }) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    switch segment {
                    case .markdown(let text): DiscussionText(markdown: text, goalID: goalID, model: model)
                    case .app(let index, let block): InlineAppCard(ref: InlineApp.Ref(surface: goalID == AttachmentImages.manager ? .manager : goalID == AttachmentImages.quickChat ? .quickChat : .goal(goalID), entryID: entry.id, index: index), block: block, model: model)
                    }
                }
            }
        } else {
            DiscussionText(markdown: entry.markdown, goalID: goalID, model: model)
        }
    }
}

/// The card's saved-state hint and the app that runs while its pane is open.
@MainActor @Observable final class PhoneInlineApp: InlineAppDelegate {
    enum Status: Equatable { case stopped, loading, running, failed(String) }
    /// `request`: the open request the message answers (#484), for the confirmation.
    struct SendRequest: Identifiable { let id = UUID(); let message: String; var request: String? = nil; let answer: (String) -> Void }
    struct LinkRequest: Identifiable { let id = UUID(); let url: URL; let answer: (Bool) -> Void }
    let ref: InlineApp.Ref
    let snapshot: String
    let title: String
    /// The request the block names (#484); a Send answers it while the goal has it open.
    let request: String?
    @ObservationIgnored private weak var model: AppModel?
    private(set) var status: Status = .stopped
    private(set) var app: InlineAppWebView?
    private(set) var hasSavedState = false
    private(set) var didSend = false
    private(set) var sendRequest: SendRequest?
    private(set) var linkRequest: LinkRequest?
    var error: String?
    @ObservationIgnored private var pending: String?? = nil
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    private let quickChatID: String?
    init(ref: InlineApp.Ref, snapshot: String, title: String, request: String? = nil, model: AppModel) {
        quickChatID = model.quickChat?.sessionID
        self.ref = ref
        self.snapshot = snapshot
        self.title = title
        self.request = request
        self.model = model
    }

    /// The open request a Send answers now, or nil for an ordinary reply.
    private var openRequest: String? {
        guard case .goal(let goalID) = ref.surface, let goal = model?.goals.first(where: { $0.id == goalID }), goal.status != "done" else { return nil }
        return InlineApp.Block(path: "", request: request).openRequest(in: goal.humanActions)
    }

    func refreshStateHint() async {
        guard status == .stopped, let model else { return }
        let generation = generation
        guard let saved = try? await model.inlineAppHasState(ref, snapshot: snapshot),
              !Task.isCancelled, self.generation == generation else { return }
        hasSavedState = saved
    }

    func run(theme: InlineAppTheme) async {
        guard status == .stopped, let model else { return }
        generation += 1
        let generation = generation
        didSend = false
        status = .loading
        do {
            async let html = model.inlineAppSnapshot(ref, snapshot: snapshot)
            async let state = model.inlineAppState(ref, snapshot: snapshot)
            let (page, saved) = try await (html, state)
            try Task.checkCancellation()
            guard self.generation == generation else { return }
            hasSavedState = saved != nil
            let app = try await InlineAppWebView.make(html: page, state: saved, title: title, theme: theme, delegate: self)
            guard self.generation == generation, !Task.isCancelled else { app.stop(); return }
            self.app = app
            status = .running
        } catch {
            guard self.generation == generation else { return }
            status = .failed(error.localizedDescription)
        }
    }

    func stop() {
        generation += 1
        flush()
        // A question still open goes away with the app: the app's call gets its answer.
        sendRequest?.answer("cancelled"); sendRequest = nil
        linkRequest?.answer(false); linkRequest = nil
        app?.stop(); app = nil
        error = nil
        status = .stopped
    }

    func reload() async -> Bool {
        guard let model else { return false }
        let generation = generation
        flush()
        do {
            try await model.reloadInlineApp(ref, snapshot: snapshot)
            return self.generation == generation
        } catch {
            if self.generation == generation { self.error = error.localizedDescription }
            return false
        }
    }

    func inlineAppSaveState(_ state: String?) {
        hasSavedState = state != nil
        pending = .some(state)
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private func flush() {
        saveTask?.cancel(); saveTask = nil
        guard let state = pending, let model else { return }
        pending = nil
        model.saveInlineAppState(ref, snapshot: snapshot, state: state)
    }

    func inlineAppSend(text: String, dataJSON: String?, title: String?) async -> String {
        guard sendRequest == nil, !didSend, let model else { return "cancelled" }
        let message: String
        do { message = try InlineApp.resultMessage(text: text, dataJSON: dataJSON) }
        catch { self.error = error.localizedDescription; return "cancelled" }
        let generation = generation
        let choice: String = await withCheckedContinuation { continuation in
            var answered = false
            sendRequest = SendRequest(message: message, request: openRequest) { value in
                guard !answered else { return }
                answered = true; continuation.resume(returning: value)
            }
        }
        guard self.generation == generation else { return "cancelled" }
        if ref.surface == .quickChat, quickChatID == nil || quickChatID != model.quickChat?.sessionID {
            sendRequest = nil
            return "cancelled"
        }
        switch choice {
        case "sent":
            if ref.surface == .quickChat { await model.messageManager(message, conversationID: quickChatID, quick: true) }
            else if ref.surface == .manager { await model.messageManager(message) }
            else if let request = openRequest { await model.reply(ref.surface.goalID, action: request, message) }
            else { await model.reply(ref.surface.goalID, message) }
        case "composer":
            model.composerInsert = AppModel.ComposerInsert(target: ref.surface == .manager ? AttachmentImages.manager : ref.surface == .quickChat ? AttachmentImages.quickChat : ref.surface.goalID, text: message)
        default: break
        }
        if self.generation == generation {
            sendRequest = nil
            didSend = choice == "sent" || choice == "composer"
        }
        return choice
    }

    func inlineAppOpenLink(_ url: URL) async -> Bool {
        guard linkRequest == nil else { return false }
        let generation = generation
        let open: Bool = await withCheckedContinuation { continuation in
            var answered = false
            linkRequest = LinkRequest(url: url) { value in
                guard !answered else { return }
                answered = true; continuation.resume(returning: value)
            }
        }
        guard self.generation == generation else { return false }
        linkRequest = nil
        if open { await UIApplication.shared.open(url) }
        return open
    }

    func inlineAppStopped(_ reason: String) {
        stop()
        status = .failed(reason)
    }
}

struct InlineAppCard: View {
    let ref: InlineApp.Ref
    let block: InlineApp.Block?
    let model: AppModel?

    var body: some View {
        if let block, let snapshot = block.snapshot, InlineApp.snapshot(snapshot, belongsTo: ref.surface) {
            if let model, model.supportsInlineApps {
                InlineAppLink(ref: ref, snapshot: snapshot, title: block.displayTitle, request: block.request, model: model)
                    .id(snapshot)
            } else {
                note(block.displayTitle, "Update ymux on your Mac (or ymuxd on the host) to use this app.")
            }
        } else if let block {
            note(block.displayTitle, block.error ?? "ymux didn't save a copy of this app.")
        } else {
            note("App", "This app block isn't valid JSON.")
        }
    }

    private func note(_ title: String, _ text: String) -> some View {
        (Text(title).bold() + Text(" isn't available: " + text)).font(.callout).foregroundStyle(.secondary)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(.separator), style: StrokeStyle(lineWidth: 1, dash: [4])))
            .accessibilityIdentifier("inlineAppNote")
    }
}

/// A fixed-height button leaves vertical gestures with the discussion's scroll view.
private struct InlineAppLink: View {
    let model: AppModel
    @State private var app: PhoneInlineApp

    init(ref: InlineApp.Ref, snapshot: String, title: String, request: String?, model: AppModel) {
        self.model = model
        _app = State(initialValue: PhoneInlineApp(ref: ref, snapshot: snapshot, title: title, request: request, model: model))
    }

    var body: some View {
        let hint = app.hasSavedState ? "Continue" : "Open"
        NavigationLink {
            InlineAppPane(app: app)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "app").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(app.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Text(hint).font(.subheadline).lineLimit(1).foregroundStyle(.secondary)
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .frame(height: 52)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(app.title)
        .accessibilityValue(hint)
        .accessibilityIdentifier("inlineApp")
        .task(id: model.connection == .connected) {
            if model.connection == .connected { await app.refreshStateHint() }
        }
    }
}

struct InlineAppPane: View {
    let app: PhoneInlineApp
    var returnToGoal: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var sendSheet: PhoneInlineApp.SendRequest?
    @State private var sendChoice = "cancelled"
    @State private var reloading = false
    @Environment(\.colorScheme) private var colorScheme

    private var theme: InlineAppTheme {
        func hex(_ color: UIColor) -> String {
            let resolved = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light))
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
            return String(format: "#%02x%02x%02x", Int(max(0, min(1, r)) * 255), Int(max(0, min(1, g)) * 255), Int(max(0, min(1, b)) * 255))
        }
        return InlineAppTheme(dark: colorScheme == .dark, background: hex(.systemBackground), text: hex(.label), secondaryText: hex(.secondaryLabel),
                              accent: hex(.tintColor), border: hex(.separator), fontSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize)
    }

    var body: some View {
        Group {
            switch app.status {
            case .running:
                if let web = app.app?.webView { InlineAppWebViewHost(webView: web) }
            case .failed(let reason):
                ContentUnavailableView("App unavailable", systemImage: "app", description: Text(reason))
            case .loading, .stopped:
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(app.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Reload App Source", systemImage: "arrow.clockwise") {
                        reloading = true
                        Task {
                            if await app.reload() { dismiss() }
                            reloading = false
                        }
                    }.disabled(reloading)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }.accessibilityLabel("App options").accessibilityIdentifier("inlineAppMenu")
            }
        }
        .task { await app.run(theme: theme) }
        .onDisappear { app.stop() }
        .onChange(of: theme) { _, theme in app.app?.setTheme(theme) }
        .onChange(of: app.sendRequest?.id) { _, _ in sendSheet = app.sendRequest }
        .onChange(of: app.didSend) { _, didSend in if didSend { if let returnToGoal { returnToGoal() } else { dismiss() } } }
        .sheet(item: $sendSheet, onDismiss: {
            // Answer after the confirmation has closed, so the pane can pop when sending finishes.
            app.sendRequest?.answer(sendChoice)
            sendChoice = "cancelled"
        }) { request in
            confirmation(request)
        }
        .alert("Open this link?", isPresented: Binding(get: { app.linkRequest != nil }, set: { if !$0 { app.linkRequest?.answer(false) } }), presenting: app.linkRequest) { request in
            Button("Open") { request.answer(true) }
            Button("Cancel", role: .cancel) { request.answer(false) }
        } message: { request in Text(request.url.absoluteString) }
        .alert("App", isPresented: Binding(get: { app.error != nil }, set: { if !$0 { app.error = nil } })) { Button("OK") { app.error = nil } } message: { Text(app.error ?? "") }
    }

    // The whole message, scrollable, so nothing the app sends is out of sight.
    private func confirmation(_ request: PhoneInlineApp.SendRequest) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(request.request.map { "It's posted as your reply to “\($0)”, as if you had typed it, and that request leaves your list." } ?? "It's posted as your reply, as if you had typed it.")
                        .font(.callout).foregroundStyle(.secondary).accessibilityIdentifier("inlineAppSendNote")
                    Text(request.message).font(.footnote.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("inlineAppSendPreview")
                }.padding()
            }
            .navigationTitle("Send from “\(app.title)”?").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { sendSheet = nil } } }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button { sendChoice = "sent"; sendSheet = nil } label: { Text("Send").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
                    Button { sendChoice = "composer"; sendSheet = nil } label: { Text("Put in Reply Box").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
                }.padding().background(.bar)
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Fills the pane with the app's own web view.
struct InlineAppWebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        attach(container)
        return container
    }
    func updateUIView(_ container: UIView, context: Context) { if webView.superview !== container { attach(container) } }
    private func attach(_ container: UIView) {
        container.subviews.forEach { $0.removeFromSuperview() }
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.frame = container.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(webView)
    }
}
