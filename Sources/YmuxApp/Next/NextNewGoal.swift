import SwiftUI
import YmuxCore
import YmuxMac
import YmuxCanvas

/// Describe the goal first; where it runs and who runs it are quiet defaults below.
struct NextNewGoalView: View {
    @Environment(\.workspaceWindow) private var workspace
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    /// The app's client state: a new-goal request reloads the draft.
    @ObservedObject var ui: WorkspaceUIState
    /// A remote composer also listens for requests from the Mac that owns the draft.
    var draftRequest = 0
    @Environment(\.workspaceTheme) private var theme
    let onCreated: (Goal) -> Void
    /// The host chip above the page (#281): ⇧Tab from the title calls this, and a change of
    /// `titleRequest` puts the cursor back in the title. A page made while the chip has focus
    /// (a host change from the keyboard) leaves focus on it.
    var backFromTitle: (() -> Void)?
    var titleRequest = 0
    var focusTitleOnAppear = true
    var topPadding = 20.0
    /// False beside an Inbox item (#398): the new goal isn't opened, the item stays.
    var opensGoal = true
    /// The draft without its context, which `context` holds, so typing there changes no SwiftUI state.
    @State private var form = NewGoalDraft()
    @State private var context = NewGoalContext()
    /// The whole draft, with the context as typed.
    private var draft: NewGoalDraft {
        get { var whole = form; whole.detail = context.text; return whole }
        nonmutating set {
            if newValue.detail != context.text { context.replace(newValue.detail) }
            var rest = newValue; rest.detail = ""; form = rest
        }
    }
    @State private var loaded = false
    @State private var focused = false
    @State private var importing = false
    @State private var attachmentEditor = AttachmentTextEditor.Handle()
    @State private var confirmDiscard = false
    @State private var choosingProject = false
    @State private var choosingAdditional = false
    @State private var error: String?
    @State private var selectionNotice = false
    @State private var recoveryID: String?
    private var draftOwner: Coordinator? { (model as? RemoteHost)?.newGoalDraftOwner ?? (model as? Coordinator) }
    private var recoveredDrafts: [RecoveredNewGoalDraft] {
        (draftOwner?.state.recoveredNewGoalDrafts ?? [:]).values.sorted { ($0.hostName, $0.draft.id) < ($1.hostName, $1.draft.id) }
    }
    private var creationBlocker: String? { (model as? RemoteHost)?.newGoalCreationBlocker(draft) }
    private func loadDraft() {
        context.tracksAttachments = model is RemoteHost
        let previous = model.newGoalDraft()
        draft = model.reconciledNewGoalDraft()
        selectionNotice = previous.project != draft.project || previous.additional != draft.additional || previous.modelSelection != draft.modelSelection
        model.stageNewGoalDraft(draft)
    }
    @FocusState private var titleFocused: Bool
    /// The option chips, reached with ⌃Tab because Tab and the arrows stay with the text.
    private enum Option: Hashable { case project, additional, model, nextAction }
    @FocusState private var option: Option?
    @FocusState private var actionFocused: Bool
    /// Where ⌃Tab or Esc goes back to: the text field that had focus.
    private enum TextTarget { case title, context, action }
    @State private var returnTo = TextTarget.context
    @State private var chips = ChipViews()
    /// The context editor's height; the corner grip changes it and it's remembered (#191).
    @AppStorage("nextNewGoalEditorHeight") private var editorHeight = NextNewGoalView.defaultEditorHeight
    @State private var resizeStart: Double?
    @State private var gripHovered = false
    static let defaultEditorHeight = 260.0
    private var optionOrder: [Option] { draft.project.isEmpty ? [.project, .model, .nextAction] : [.project, .additional, .model, .nextAction] }
    /// Why "You go first" isn't available on this host, if it isn't: an older ymuxd would
    /// start the lead anyway (#282).
    private var goFirstUnavailable: String? {
        guard let remote = model as? RemoteHost, !remote.canStartGoalWithUserAction else { return nil }
        return "update ymux on \(remote.config.name)"
    }
    private var validModel: Bool { draft.modelSelection.isEmpty || model.view.availableModelChoices.contains { $0.id == draft.modelSelection } }
    private func set(_ change: (inout NewGoalDraft) -> Void) { change(&draft); model.stageNewGoalDraft(draft) }

    var body: some View {
        // The placeholder, the counter, the Create button and a remote host's attachment warning
        // read the context through `draft`, which SwiftUI doesn't observe. These are what they
        // show of it, so the page re-renders when one changes and not on every key.
        let _ = (context.isEmpty, context.shownCount, context.hasAttachments, context.replaced)
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TextField("What should get done?", text: Binding(get: { draft.title }, set: { v in set { $0.title = v } }), axis: .vertical)
                        .font(.title2.weight(.semibold)).textFieldStyle(.plain).focused($titleFocused).lineLimit(1...3)
                        // ⇧Tab goes up to the host chip when there is one; Tab still goes to the context.
                        .onKeyPress(keys: [.tab, KeyEquivalent("\u{19}")]) { press in
                            guard let backFromTitle, press.key != .tab || press.modifiers.contains(.shift) else { return .ignored }
                            backFromTitle(); return .handled
                        }
                    ZStack(alignment: .topLeading) {
                        AttachmentTextEditor(text: Binding(get: { context.text }, set: { v in context.typed(v); model.stageNewGoalDraft(draft) }), focused: $focused, fontSize: workspaceView.state.settings.discussionTextSize, backgroundColor: .clear, label: "Goal context", handle: attachmentEditor, attachmentPaste: { paste in
                            do { let result = try LedgerAttachments.pasteboard(paste.board, directory: model.newGoalDraftDirectory(draft), namespace: draft.id); error = nil; return result }
                            catch { self.error = error.localizedDescription; throw error }
                        })
                        if draft.detail.isEmpty {
                            Text("Context, constraints, and how you'll know it's done. Markdown, pasted images and files all work.")
                                .foregroundStyle(.tertiary).padding(.leading, 10).padding(.top, 6).allowsHitTesting(false)
                        }
                    }
                    .frame(height: editorHeight)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 8).fill(theme.surfaceColor))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? theme.focusColor.opacity(0.6) : theme.borderColor))
                    // Just outside the corner, so it never covers the text's scroll bar.
                    .overlay(alignment: .bottomTrailing) { resizeGrip.offset(x: 12, y: 12) }
                    if draft.detail.count > 7000 {
                        Text("\(draft.detail.count) / 8,000 characters").font(.caption).foregroundStyle(draft.detail.count > 8000 ? theme.dangerColor : .secondary)
                    }
                    options
                    if selectionNotice {
                        Text("Some project or model choices aren't available on this host. Review the options before creating the goal.").font(.callout).foregroundStyle(.secondary)
                    }
                    if let creationBlocker { Text(creationBlocker).font(.callout).foregroundStyle(theme.dangerColor) }
                    if draft.workState == "human" {
                        TextField("What do you need to do first?", text: Binding(get: { draft.humanAction }, set: { v in set { $0.humanAction = v } }))
                            .textFieldStyle(.roundedBorder).focused($actionFocused)
                        // Tab from the Next-action chip comes here; ⇧Tab goes back to it.
                        .onKeyPress(keys: [.tab, KeyEquivalent("\u{19}")]) { press in
                            guard press.key != .tab || press.modifiers.contains(.shift) else { return .ignored }
                            option = .nextAction; return .handled
                        }
                    }
                    if draft.workState == "human", let reason = goFirstUnavailable {
                        Text("You can't go first on this host: \(reason). Choose “Starts right away” or another host.").font(.callout).foregroundStyle(theme.dangerColor)
                    }
                    if let error { Text(error).font(.callout).foregroundStyle(theme.dangerColor) }
                }
                .padding(.horizontal, 20).padding(.bottom, 20).padding(.top, topPadding).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
            }
            Divider()
            HStack {
                // A tab has nothing to cancel back to; the draft is kept when you leave it (#129).
                Menu {
                    Button("Discard draft…", role: .destructive) { confirmDiscard = true }
                    if !recoveredDrafts.isEmpty {
                        Menu("Recover previous host draft") {
                            ForEach(recoveredDrafts, id: \.draft.id) { saved in
                                Button(saved.hostName + ": " + (saved.draft.title.isEmpty ? "Untitled draft" : saved.draft.title)) { recoveryID = saved.draft.id }
                            }
                        }
                    }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                Button { importing = true } label: { Image(systemName: "paperclip") }.buttonStyle(.borderless).help("Attach files")
                Spacer()
                Button(draft.workState == "human" ? "Create" : "Create and Start") { create() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(Shortcuts.button(.send))
                    .disabled(!draft.canCreate || !validModel || creationBlocker != nil || (draft.workState == "human" && goFirstUnavailable != nil))
            }.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .onAppear { loadDraft(); loaded = true; if focusTitleOnAppear { titleFocused = true } }
        .onChange(of: titleRequest) { _, _ in option = nil; titleFocused = true }
        // Starting a goal from another goal's menu replaces the draft while this is open (#130).
        .onChange(of: ui.newGoalRequest) { _, _ in loadDraft(); error = nil; titleFocused = true }
        .onChange(of: draftRequest) { _, _ in loadDraft(); error = nil; titleFocused = true }
        .onChange(of: workspaceView.projects.map(\.id)) { _, _ in if loaded { loadDraft() } }
        .onChange(of: workspaceView.availableModelChoices.map(\.id)) { _, _ in if loaded { loadDraft() } }
        .onDisappear { if loaded { try? model.flushGoalLedgerDrafts() } }
        .onReceive(NotificationCenter.default.publisher(for: .newGoalOptions)) { _ in
            guard workspace.receivesRequests else { return }
            if option != nil { leaveOptions() } else { returnTo = titleFocused ? .title : actionFocused ? .action : .context; option = .project }
        }
        // The picker took focus; give it back to its chip.
        .onChange(of: choosingProject) { _, open in if !open && option == nil && chips.reopen { chips.reopen = false; DispatchQueue.main.async { option = .project } } }
        .onChange(of: choosingAdditional) { _, open in if !open && option == nil && chips.reopen { chips.reopen = false; DispatchQueue.main.async { option = .additional } } }
        .alert("Discard this draft?", isPresented: $confirmDiscard) {
            Button("Keep", role: .cancel) {}
            Button("Discard", role: .destructive) {
                do { try model.discardNewGoalDraft(); draft = model.newGoalDraft(); model.stageNewGoalDraft(draft); error = nil; titleFocused = true }
                catch { self.error = error.localizedDescription }
            }
        } message: { Text("The title, context and attachments are removed.") }
        .alert("Replace this draft with the saved host draft?", isPresented: Binding(get: { recoveryID != nil }, set: { if !$0 { recoveryID = nil } })) {
            Button("Keep current draft", role: .cancel) { recoveryID = nil }
            Button("Recover draft", role: .destructive) {
                do { if let recoveryID { try draftOwner?.recoverNewGoalDraft(recoveryID); loadDraft(); error = nil } }
                catch { self.error = error.localizedDescription }
                recoveryID = nil
            }
        } message: { Text("The current title, context and options are replaced. The saved host draft remains available to recover again.") }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            do {
                let urls = try result.get()
                guard urls.count <= 20 else { throw YmuxError.message("Attach up to 20 files at a time") }
                let markdown = try urls.map { try LedgerAttachments.file($0, directory: model.newGoalDraftDirectory(draft), namespace: draft.id) }.joined(separator: "\n\n")
                if !attachmentEditor.insertAttachment(markdown) {
                    set { $0.detail += ($0.detail.isEmpty ? "" : "\n\n") + markdown + "\n" }
                }
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }

    /// The context editor's corner grip (#191): drag down to make it taller, up to
    /// shrink it; double-click restores the default. Measured in global coordinates
    /// because the grip moves as the editor grows.
    private var resizeGrip: some View {
        Path { path in
            for inset in [3.0, 7.0] {
                path.move(to: CGPoint(x: 11, y: inset)); path.addLine(to: CGPoint(x: inset, y: 11))
            }
        }
        .stroke(Color.secondary.opacity(gripHovered || resizeStart != nil ? 0.8 : 0.45), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
        .frame(width: 14, height: 14)
        .padding(4)
        .contentShape(Rectangle())
        .onHover { inside in
            guard inside != gripHovered else { return }
            gripHovered = inside
            if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
        }
        .onDisappear { if gripHovered { gripHovered = false; NSCursor.pop() } }
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                let start = resizeStart ?? editorHeight
                resizeStart = start
                editorHeight = min(max(start + value.translation.height, 120), 2400)
            }
            .onEnded { _ in resizeStart = nil })
        .onTapGesture(count: 2) { editorHeight = Self.defaultEditorHeight }
        .help("Drag to resize the context box · double-click to reset")
        .accessibilityLabel("Resize context box")
    }

    /// Project, model and who goes first, as one row of quiet menus.
    private var options: some View {
        let available = workspaceView.availableModelChoices
        return HStack(spacing: 14) {
            Button { choosingProject = true } label: {
                if !draft.project.isEmpty { chip("folder", workspaceView.goalProjectName(draft.project)) }
                else if draft.newProject == true { chip("folder.badge.plus", "New project") }
                else { chip("folder", "Any project") }
            }
                .buttonStyle(.plain).fixedSize().help("Choose a project; type to filter")
                .optionChip(.project, $option, chips)
                .popover(isPresented: $choosingProject, arrowEdge: .bottom) {
                    ProjectPicker(targets: workspaceView.projectTargets(), archivedTargets: workspaceView.projectTargets(archived: true), current: draft.project, newProject: draft.newProject == true, choose: { id in
                        set { $0.project = id; $0.newProject = nil; if id.isEmpty { $0.additional = [] } else { $0.additional.remove(id) } }
                        choosingProject = false
                    }, chooseNew: {
                        set { $0.project = ""; $0.additional = []; $0.newProject = true }
                        choosingProject = false
                    }, noneTitle: "Let the lead agent choose")
                }
            if !draft.project.isEmpty {
                Button { choosingAdditional = true } label: { chip("plus", draft.additional.isEmpty ? "Also uses…" : "+\(draft.additional.count) projects") }
                    .buttonStyle(.plain).fixedSize().help("Other projects this goal uses; type to filter")
                    .optionChip(.additional, $option, chips)
                    .popover(isPresented: $choosingAdditional, arrowEdge: .bottom) {
                        ProjectPicker(targets: workspaceView.projectTargets().filter { $0.targetID != draft.project }, archivedTargets: workspaceView.projectTargets(archived: true).filter { $0.targetID != draft.project }, current: "", choose: { id in
                            set { if $0.additional.contains(id) { $0.additional.remove(id) } else { $0.additional.insert(id) } }
                        }, checked: draft.additional)
                    }
            }
            Menu {
                Button(model.view.defaultModelChoice.map { "App default (\($0.shortLabel))" } ?? "App default") { set { $0.modelSelection = "" } }
                ForEach(AgentProvider.allCases) { provider in
                    Section(provider.title) {
                        ForEach(available.filter { $0.provider == provider }) { choice in Button(choice.model + " · " + (choice.effort.isEmpty ? "default" : choice.effort)) { set { $0.modelSelection = choice.id } } }
                    }
                }
            } label: { chip("cpu", available.first { $0.id == draft.modelSelection }.map { $0.model + " · " + $0.effort } ?? model.view.defaultModelChoice.map { "Default model (\($0.shortLabel))" } ?? "Default model") }.fixedSize()
                .optionChip(.model, $option, chips)
            Menu {
                Button("The lead agent starts right away") { set { $0.workState = "agent" } }
                Button(goFirstUnavailable.map { "I'll do something first (\($0))" } ?? "I'll do something first") { set { $0.workState = "human" }; focusAction() }
                    .disabled(goFirstUnavailable != nil)
            } label: { chip(draft.workState == "human" ? "person" : "play", draft.workState == "human" ? "You go first" : "Starts right away") }.fixedSize()
                .optionChip(.nextAction, $option, chips)
            Spacer()
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .onKeyPress(phases: .down) { press in optionKey(press) }
        // Removing a project hides "Also uses…" while it may have focus.
        .onChange(of: draft.project.isEmpty) { _, _ in if let current = option, !optionOrder.contains(current) { option = .project } }
    }
    /// Keys on a focused chip: Tab, ⇧Tab, ← and → move between chips (wrapping),
    /// ↩, Space and ↓ open it, Esc goes back to the text. ⌘ keys pass through.
    private func optionKey(_ press: KeyPress) -> KeyPress.Result {
        guard let current = option, !press.modifiers.contains(.command), let index = optionOrder.firstIndex(of: current) else { return .ignored }
        func move(_ step: Int) -> KeyPress.Result { option = optionOrder[(index + step + optionOrder.count) % optionOrder.count]; return .handled }
        switch press.key {
        case .tab where !press.modifiers.contains(.shift) && current == .nextAction && draft.workState == "human": focusAction(); return .handled
        case .tab: return move(press.modifiers.contains(.shift) ? -1 : 1)
        case KeyEquivalent("\u{19}"), .leftArrow: return move(-1)
        case .rightArrow: return move(1)
        case .escape: leaveOptions(); return .handled
        case .return, .space, .downArrow: open(current); return .handled
        default: return .ignored
        }
    }
    private func open(_ option: Option) {
        if option == .project { chips.reopen = true; choosingProject = true; return }
        if option == .additional { chips.reopen = true; choosingAdditional = true; return }
        if chips.openMenu(option) { return }
        NSSound.beep()
    }
    private func leaveOptions() {
        option = nil
        switch returnTo {
        case .title: titleFocused = true
        case .action where draft.workState == "human": actionFocused = true
        default: focused = true
        }
    }
    /// "You go first" needs its action written, so the cursor goes there (the field appears with the change).
    private func focusAction() {
        option = nil
        DispatchQueue.main.async { actionFocused = true }
    }
    private func chip(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).font(.callout).foregroundStyle(.secondary).lineLimit(1)
    }
    private func create() {
        do {
            model.stageNewGoalDraft(draft)
            let goal = try model.createGoal(from: draft)
            loaded = false
            if opensGoal { model.ui.openGoalDiscussion(goal.id) }
            onCreated(goal)
        } catch { self.error = error.localizedDescription }
    }
}

/// The new goal's context, kept out of SwiftUI's state like the reply box's text: the editor
/// already shows what was typed, and the page re-renders only when what it shows of the text
/// changes (whether it's empty, the count past 7,000 characters, attachment links).
@Observable @MainActor private final class NewGoalContext {
    @ObservationIgnored private(set) var text = ""
    private(set) var isEmpty = true
    /// The character count once the page shows it (past 7,000), otherwise 0.
    private(set) var shownCount = 0
    /// Whether the text links an attachment, kept only where it matters: a remote host
    /// can't take attachments yet.
    private(set) var hasAttachments = false
    @ObservationIgnored var tracksAttachments = false
    /// Increments when the text changes from outside the editor (a loaded or recovered
    /// draft, an attached file), telling the editor to show the new text.
    private(set) var replaced = 0
    func typed(_ value: String) { text = value; refresh() }
    func replace(_ value: String) { text = value; refresh(); replaced += 1 }
    private func refresh() {
        if isEmpty != text.isEmpty { isEmpty = text.isEmpty }
        // No more characters than UTF-16 units, which the editor's string knows without counting.
        let count = text.utf16.count > 7000 ? text.count : 0
        let shown = count > 7000 ? count : 0
        if shownCount != shown { shownCount = shown }
        let attached = tracksAttachments && !LedgerMarkdown.attachmentTargets(in: text).isEmpty
        if hasAttachments != attached { hasAttachments = attached }
    }
}

/// The composer's option chips as AppKit views, so ↩ can open the menu under one.
@MainActor private final class ChipViews {
    fileprivate var views: [AnyHashable: Weak<NSView>] = [:]
    /// The project picker was opened from the keyboard, so its chip gets focus back.
    var reopen = false

    /// SwiftUI exposes a borderless Menu as an accessibility element. Find the
    /// enabled menu at the focused chip's marker and invoke its native action.
    func openMenu(_ key: AnyHashable) -> Bool {
        guard let view = views[key]?.value, let window = view.window else { return false }
        let frame = window.convertToScreen(view.convert(view.bounds, to: nil))
        let center = NSPoint(x: frame.midX, y: frame.midY)
        var visited = Set<ObjectIdentifier>()
        var match: (node: AnyObject, role: String, area: CGFloat)?
        func find(_ node: AnyObject) {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return }
            if let view = node as? NSView, view.isHiddenOrHasHiddenAncestor { return }
            let role = node.accessibilityRole?()?.rawValue ?? ""
            if let rect = node.accessibilityFrame?() {
                if role == "AXScrollArea", !rect.contains(center) { return }
                if ["AXMenuButton", "AXPopUpButton", "AXButton"].contains(role),
                   rect.width > 1, rect.height > 1, rect.contains(center), node.isAccessibilityEnabled?() != false {
                    let area = rect.width * rect.height
                    if area < (match?.area ?? .infinity) { match = (node, role, area) }
                    return
                }
            }
            if let children = node.accessibilityChildren?(), !children.isEmpty {
                for child in children { find(child as AnyObject) }
            } else if let view = node as? NSView {
                for child in view.subviews { find(child) }
            }
        }
        find(window)
        guard let (node, role, _) = match else { return false }
        if role != "AXButton", node.accessibilityPerformShowMenu?() == true { return true }
        return node.accessibilityPerformPress?() == true || node.accessibilityPerformShowMenu?() == true
    }
}
private struct ChipMarker: NSViewRepresentable {
    let key: AnyHashable
    let chips: ChipViews
    func makeNSView(context: Context) -> NSView { let view = PassthroughView(); chips.views[key] = Weak(view); return view }
    func updateNSView(_ view: NSView, context: Context) { chips.views[key] = Weak(view) }
    final class PassthroughView: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
}
private struct OptionChip<Value: Hashable>: ViewModifier {
    let value: Value
    let focus: FocusState<Value?>.Binding
    let chips: ChipViews
    @Environment(\.workspaceTheme) private var theme
    func body(content: Content) -> some View {
        content
            .background(ChipMarker(key: value, chips: chips))
            // Focus sits behind the chip: a focusable menu draws in the accent colour.
            .background { Color.clear.focusable().focused(focus, equals: value).focusEffectDisabled() }
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(theme.focusColor, lineWidth: 2).padding(-4).opacity(focus.wrappedValue == value ? 0.85 : 0).allowsHitTesting(false) }
    }
}
private extension View {
    func optionChip<Value: Hashable>(_ value: Value, _ focus: FocusState<Value?>.Binding, _ chips: ChipViews) -> some View {
        modifier(OptionChip(value: value, focus: focus, chips: chips))
    }
}

/// Type-to-filter project choice, matched like the ⌘P switcher. Without
/// `chooseNew` it offers only existing projects, as quick chat does (#120).
/// Every project selector uses it (#142).
struct ProjectPicker: View {
    @Environment(\.workspaceTheme) private var theme
    let targets: [NavigationTarget]
    /// Archived projects (#298), listed after "Show archived projects" and found by search only then.
    var archivedTargets: [NavigationTarget] = []
    let current: String
    var newProject = false
    let choose: (String) -> Void
    var chooseNew: (() -> Void)?
    /// A leading row that chooses no project ("" is passed to `choose`).
    var noneTitle: String?
    /// Several projects: rows show these as checked, `choose` toggles one, and the picker stays open.
    var checked: Set<String>?
    var focusOnAppear = true
    var height: CGFloat = 280
    @State private var query = ""
    @State private var index = NavigationSearchIndex([])
    @State private var results: [NavigationTarget] = []
    @State private var selected = 0
    @State private var showArchived = false
    @FocusState private var fieldFocused: Bool
    private var shownTargets: [NavigationTarget] { showArchived ? targets + archivedTargets : targets }
    /// The none and "New project" rows lead the list until the user types.
    private var offersFixed: Bool { query.trimmingCharacters(in: .whitespaces).isEmpty }
    private var fixed: [String] { offersFixed ? (noneTitle == nil ? [] : ["any"]) + (chooseNew == nil ? [] : ["new"]) : [] }
    private var fixedRows: Int { fixed.count }
    private var rowCount: Int { results.count + fixedRows }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Find a project", text: $query).textFieldStyle(.plain).font(.body).focused($fieldFocused)
                .onSubmit { activate(selected) }
                .onKeyPress(.upArrow) { move(-1); return .handled }
                .onKeyPress(.downArrow) { move(1); return .handled }
                .padding(10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(fixed.enumerated()), id: \.element) { position, id in
                            if id == "any" { row(position, id: id, symbol: chooseNew == nil ? "minus.circle" : "sparkles", title: noneTitle ?? "", subtitle: "", chosen: current.isEmpty && !newProject) }
                            else { row(position, id: id, symbol: "folder.badge.plus", title: "New project", subtitle: "The lead agent names and creates it", chosen: current.isEmpty && newProject) }
                        }
                        ForEach(Array(results.enumerated()), id: \.element.id) { offset, target in
                            row(offset + fixedRows, id: target.id, symbol: target.iconSymbol, title: target.title, subtitle: target.subtitle, chosen: checked?.contains(target.targetID) ?? (target.targetID == current))
                        }
                        if rowCount == 0 { Text(shownTargets.isEmpty ? "No projects" : "No matching projects").foregroundStyle(.secondary).padding(20) }
                    }.padding(6)
                }.frame(height: height)
                .onChange(of: selected) { _, value in if let id = rowID(value) { proxy.scrollTo(id) } }
            }
            if !archivedTargets.isEmpty {
                Divider()
                Button { showArchived.toggle() } label: {
                    Label(showArchived ? "Hide archived projects" : "Show \(archivedTargets.count) archived project\(archivedTargets.count == 1 ? "" : "s")", systemImage: "archivebox")
                        .font(.callout).foregroundStyle(theme.secondaryTextColor).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 8)
                .help(showArchived ? "Leave archived projects out of the list" : "Choosing an archived project for new work unarchives it")
                .accessibilityIdentifier("showArchivedProjects")
            }
        }
        .frame(width: 340)
        .onAppear {
            // A chosen project that's archived is listed, so its checkmark shows.
            showArchived = archivedTargets.contains { $0.targetID == current || checked?.contains($0.targetID) == true }
            index = NavigationSearchIndex(shownTargets); search()
            // The popover re-hosts its content after first layout; focusing now would bind the detached field.
            if focusOnAppear { DispatchQueue.main.async { fieldFocused = true } }
        }
        .onChange(of: query) { _, _ in search() }
        .onChange(of: targets) { _, _ in index = NavigationSearchIndex(shownTargets); search() }
        .onChange(of: archivedTargets) { _, _ in index = NavigationSearchIndex(shownTargets); search() }
        .onChange(of: showArchived) { _, _ in index = NavigationSearchIndex(shownTargets); search() }
    }
    private func row(_ position: Int, id: String, symbol: String, title: String, subtitle: String, chosen: Bool) -> some View {
        Button { activate(position) } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1)
                    if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                }
                Spacer(minLength: 0)
                if checked != nil { Image(systemName: chosen ? "checkmark.square.fill" : "square").foregroundStyle(chosen ? Color.accentColor : .secondary) }
                else if chosen { Image(systemName: "checkmark").foregroundStyle(.secondary) }
            }.padding(.horizontal, 8).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
                .background(position == selected ? theme.selectionColor : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).id(id).help(subtitle.isEmpty ? title : title + "\n" + subtitle)
            .accessibilityAddTraits(position == selected ? .isSelected : [])
    }
    private func search() { results = index.search(query, limit: 200).targets; selected = 0 }
    /// Rows are identified by target, not position: a positional id lets the lazy
    /// stack keep drawing rows from an earlier query after the results change.
    private func rowID(_ position: Int) -> String? {
        if position < fixedRows { return fixed[position] }
        let offset = position - fixedRows
        return results.indices.contains(offset) ? results[offset].id : nil
    }
    private func move(_ delta: Int) { selected = max(0, min(rowCount - 1, selected + delta)) }
    private func activate(_ position: Int) {
        if position < fixedRows { if fixed[position] == "any" { choose("") } else { chooseNew?() }; return }
        let offset = position - fixedRows
        guard results.indices.contains(offset) else { return }
        choose(results[offset].targetID)
    }
}

/// A form control that shows the chosen project and opens the filterable picker (#142).
struct ProjectChoiceButton: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    @Binding var selection: String
    /// The label and row for no project; nil when one must be chosen.
    var noneTitle: String?
    var placeholder = "Choose a project…"
    var excluding: Set<String> = []
    @State private var choosing = false
    var body: some View {
        Button { choosing = true } label: {
            HStack(spacing: 4) {
                Text(workspaceView.projects.first { $0.id == selection }.map { workspaceView.isProjectArchived($0.id) ? $0.name + " (archived)" : $0.name } ?? (selection.isEmpty ? noneTitle ?? placeholder : selection)).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .help("Choose a project; type to filter")
        .popover(isPresented: $choosing, arrowEdge: .bottom) {
            ProjectPicker(targets: workspaceView.projectTargets().filter { !excluding.contains($0.targetID) }, archivedTargets: workspaceView.projectTargets(archived: true).filter { !excluding.contains($0.targetID) }, current: selection, choose: { id in
                selection = id; choosing = false
            }, noneTitle: noneTitle)
        }
    }
}

/// New goal with a host chip when there are remote hosts (step 6b): the page's projects,
/// models are the chosen host's; the draft belongs to this Mac and the goal is created there. The chip looks
/// like the option chips under the context (#281) and sits first in the tab order: ⇧Tab
/// from the title reaches it, Tab or Esc goes back to the title, ← and → switch host,
/// and ↩, Space or ↓ open its menu.
struct NewGoalHostChooser: View {
    @LiveModel var local: any WorkspaceHost
    @ObservedObject var draftUI: WorkspaceUIState
    let onCreated: (Goal) -> Void
    /// Beside an Inbox item (#398): the new goal isn't opened, and × makes a side goal an ordinary one.
    var opensGoal = true
    var detach: (() -> Void)? = nil
    /// Why it isn't a side goal, beside an Inbox item whose host can't make one (#398).
    var note: String? = nil
    @ObservedObject private var remotes = RemoteHosts.shared
    @AppStorage("nextNewGoalHost") private var hostID = ""
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspaceWindow) private var workspace
    private enum Focus: Hashable { case host }
    @FocusState private var focus: Focus?
    @State private var chips = ChipViews()
    @State private var titleRequest = 0
    private var originID: String? { local.newGoalDraft().spunOffFrom }
    private var remote: RemoteHost? {
        if let originID { return NextWorkspaceView.host(of: .goal(originID), local: local.view) }
        return remotes.host(id: hostID)
    }
    private var host: any WorkspaceHost { remote ?? local }
    private var canChooseHost: Bool { originID == nil && !remotes.hosts.isEmpty }
    var body: some View {
        VStack(spacing: 0) {
            if originID == nil, let note {
                Label(note, systemImage: "info.circle").font(.callout).foregroundStyle(theme.secondaryTextColor).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20).padding(.top, 20).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
                    .accessibilityIdentifier("new-goal-note")
            }
            if let originID {
                let originTitle = GoalActions.goal(host, originID)?.title
                let suffix = remote.map { " on " + $0.config.name } ?? ""
                HStack(spacing: 6) {
                    Label(originTitle.map { "Side goal from \($0)\(suffix)" } ?? "Side goal\(suffix)", systemImage: "arrow.turn.down.right").lineLimit(1)
                    Button(action: detachOrigin) { Image(systemName: "xmark").font(.caption.weight(.semibold)) }
                        .buttonStyle(.borderless)
                        .foregroundStyle(theme.secondaryTextColor)
                        .help(originTitle.map { "Make it an ordinary goal, not linked to \($0)" } ?? "Make it an ordinary goal")
                        .accessibilityLabel("Not a side goal").accessibilityIdentifier("new-goal-detach")
                    Spacer(minLength: 0)
                }
                    .font(.callout).foregroundStyle(theme.secondaryTextColor)
                    .padding(.horizontal, 20).padding(.top, 20).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
            } else if canChooseHost {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Menu {
                        Picker("Host", selection: $hostID) {
                            Label("This Mac", systemImage: "desktopcomputer").tag("")
                            ForEach(remotes.hosts, id: \.config.id) { remote in
                                Label(remote.config.name + (remote.isConnected ? "" : " (offline)"), systemImage: remote.isConnected ? "icloud" : "icloud.slash").tag(remote.config.id)
                            }
                        }.pickerStyle(.inline).labelsHidden()
                    } label: {
                        Label("On " + (remote?.config.name ?? "This Mac"), systemImage: remote.map { $0.isConnected ? "icloud" : "icloud.slash" } ?? "desktopcomputer")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    // Grey like the Project chip: a borderless menu draws its label in the tint (the
                    // accent), which made the line compete with the title. The focus outline shows focus.
                    // (A plain-button menu is grey too, but ↩/Space can't open it through AX.)
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(.secondary)
                    .help("The host the goal runs on · ← → to switch")
                    .accessibilityLabel("Host for the new goal").accessibilityValue(remote?.config.name ?? "This Mac")
                    .optionChip(Focus.host, $focus, chips)
                    // The menu insets its label; line the icon up with the title.
                    .padding(.leading, -3.5)
                    if let remote, !remote.isConnected {
                        Text("Offline: the goal is created when it's back").font(.caption).foregroundStyle(theme.secondaryTextColor)
                    }
                    Spacer()
                }
                .onKeyPress(phases: .down) { press in hostKey(press) }
                .padding(.horizontal, 20).padding(.top, 20).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
            }
            NextNewGoalView(model: host, ui: host.ui, draftRequest: remote == nil ? 0 : draftUI.newGoalRequest, onCreated: onCreated,
                            backFromTitle: canChooseHost ? { focus = .host } : nil,
                            titleRequest: titleRequest, focusTitleOnAppear: !canChooseHost || focus != .host,
                            // Close to the title it belongs to; the focus outline still clears it.
                            topPadding: canChooseHost || originID != nil ? 8 : 20, opensGoal: opensGoal)
                .id((remote?.config.id ?? "local") + ":" + (originID ?? ""))
        }
    }
    private func detachOrigin() {
        if let detach { detach(); return }
        do { try local.ui.detachNewSideGoal() }
        catch { draftUI.errorMessage = error.localizedDescription }
    }
    /// Keys on the focused host chip. ⇧Tab leaves the page for the sidebar, as it did from the title.
    private func hostKey(_ press: KeyPress) -> KeyPress.Result {
        guard focus == .host, !press.modifiers.contains(.command) else { return .ignored }
        switch press.key {
        // The window's own previous key view is the chip itself, so ⇧Tab would stay put.
        case KeyEquivalent("\u{19}"), .tab where press.modifiers.contains(.shift): guard let workspace else { return .ignored }; workspace.commands.keyboard.focus(.sidebar); return .handled
        case .tab, .escape: titleRequest += 1; return .handled
        case .leftArrow: step(-1); return .handled
        case .rightArrow: step(1); return .handled
        case .return, .space, .downArrow:
            if chips.openMenu(Focus.host) { return .handled }
            NSSound.beep(); return .handled
        default: return .ignored
        }
    }
    /// The next or previous host, wrapping; an unknown saved host counts as This Mac.
    private func step(_ delta: Int) {
        let ids = [""] + remotes.hosts.map(\.config.id)
        let index = ids.firstIndex(of: remote?.config.id ?? "") ?? 0
        hostID = ids[(index + delta + ids.count) % ids.count]
    }
}
