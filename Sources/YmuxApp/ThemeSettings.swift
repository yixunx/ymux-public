import SwiftUI
import YmuxCore

struct ThemeSettings: View {
    let model: Coordinator
    @State private var files: ThemeFiles?
    @State private var editing: WorkspaceTheme?
    @State private var deleting = false
    /// The choice until it's applied (#496), so the next arrow key moves on from it.
    @State private var choice: String?
    private var theme: WorkspaceTheme { model.view.state.settings.workspaceTheme }
    var body: some View {
        Section {
            HStack {
                Text(theme.title).fontWeight(.medium).lineLimit(1)
                Spacer()
                Button("Duplicate…") { editing = theme.duplicate() }
                Button("Edit…") { editing = theme }.disabled(!theme.isCustom)
                Button("Delete…", role: .destructive) { deleting = true }.disabled(!theme.isCustom)
            }
            ThemeGalleryView(themes: model.view.state.settings.workspaceThemes, selected: choice ?? theme.id) { id in
                choice = id
                ThemeChange.choose(id, model: model)
            }
            .onChange(of: theme.id) { _, _ in choice = nil }
        } header: { Text("Theme").id("theme") } footer: {
            SettingsNote("Applies to the workspace, discussion and terminals. Click a theme, or use the arrow keys, to switch. Duplicate a theme to customize its colors.")
        }
        let files = files ?? model.themeFiles
        Section {
            ThemeFilesInfo(files: files)
            .onReceive(model.$themeFiles) { self.files = $0 }
            .sheet(item: $editing) { theme in ThemeEditor(model: model, theme: theme) }
            .alert("Delete \(theme.title)?", isPresented: $deleting) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) {
                    do { try model.deleteCustomTheme(theme.id) } catch { model.ui.errorMessage = error.localizedDescription }
                }
            } message: { Text("The app will switch to Classic. Built-in themes are always available.") }
        } header: { Text("Theme files").id("themeFiles") } footer: {
            SettingsNote("ymux loads each .json file in \(files.folder.path) as a theme and reloads it when it changes. To have an agent make or edit a theme, point it at README.md in that folder.")
        }
    }
}

private struct ThemeEditor: View {
    let model: Coordinator
    @Environment(\.dismiss) var dismiss
    @State private var draft: WorkspaceTheme
    @State private var error: String?
    init(model: Coordinator, theme: WorkspaceTheme) { self.model = model; _draft = State(initialValue: theme) }
    private var validationError: String? {
        do { _ = try draft.validatedCustomTheme(); return nil } catch { return error.localizedDescription }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Custom theme").font(.title2.bold())
            TextField("Theme name", text: $draft.title).textFieldStyle(.roundedBorder)
            ThemePreview(theme: draft)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Base").font(.headline)
                    colorRow("Workspace background", \.background)
                    colorRow("Canvas background", \.canvas)
                    colorRow("Discussion cards and editors", \.surface)
                    colorRow("Discussion headers", \.raised)
                    colorRow("Accent (buttons and primary actions)", \.accent)
                    colorRow("Code blocks", \.code)
                    colorRow("Terminal background", \.terminal)
                    colorRow("Terminal text", \.foreground)
                    Text("Interface").font(.headline).padding(.top, 6)
                    Text("Colors you haven't set follow the base colors.").font(.caption).foregroundStyle(.secondary)
                    ForEach(WorkspaceTheme.Role.allCases) { role in roleRow(role) }
                    Text("Code in the review").font(.headline).padding(.top, 6)
                    Text("Colors you haven't set follow the terminal palette or the defaults.").font(.caption).foregroundStyle(.secondary)
                    ForEach(WorkspaceTheme.SyntaxToken.allCases) { token in syntaxRow(token) }
                }.padding(.trailing, 12)
            }.frame(height: 300)
            if let message = validationError ?? error { Text(message).font(.caption).foregroundStyle(.orange) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save theme") {
                    do { try model.saveCustomTheme(draft); dismiss() } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(validationError != nil)
            }
        }.padding(24).frame(width: 560)
    }
    private func colorRow(_ title: String, _ key: WritableKeyPath<WorkspaceTheme, String>) -> some View {
        row(title, Binding(get: { draft[keyPath: key] }, set: { draft[keyPath: key] = $0 }))
    }
    /// Shows the derived color until the role is set; then the theme keeps its own.
    private func roleRow(_ role: WorkspaceTheme.Role) -> some View {
        HStack {
            row(role.title, Binding(get: { draft.color(role) }, set: { value in
                var roles = draft.roles ?? [:]; roles[role.rawValue] = value; draft.roles = roles
            }))
            Button { draft.roles?[role.rawValue] = nil } label: { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(.borderless).help("Follow the base colors").accessibilityLabel("Reset " + role.title)
                .disabled(draft.roles?[role.rawValue] == nil)
        }
    }
    private func syntaxRow(_ token: WorkspaceTheme.SyntaxToken) -> some View {
        HStack {
            row(token.label, Binding(get: { ReviewPage.syntaxColors(draft)[token.rawValue] ?? "" }, set: { value in
                var syntax = draft.syntax ?? [:]; syntax[token.rawValue] = value; draft.syntax = syntax
            }))
            Button { draft.syntax?[token.rawValue] = nil } label: { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(.borderless).help("Follow the default").accessibilityLabel("Reset " + token.label)
                .disabled(draft.syntax?[token.rawValue] == nil)
        }
    }
    private func row(_ title: String, _ hex: Binding<String>) -> some View {
        HStack {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            ThemeColorPicker(title: title, hex: hex)
            TextField("Hex", text: hex)
                .textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced)).frame(width: 90)
                .accessibilityLabel(title + " hex")
        }
    }
}

/// A small workspace in the theme's colors: sidebar with a selected row and
/// statuses, a discussion card with a link and code, a focused editor, the
/// accent button and a terminal line (#181).
struct ThemePreview: View {
    let theme: WorkspaceTheme
    private func c(_ hex: String) -> Color { Color(nsColor: NSColor(themeHex: WorkspaceTheme.normalizedHex(hex) ?? "000000")) }
    private func c(_ role: WorkspaceTheme.Role) -> Color { c(theme.color(role)) }
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text("NEEDS YOU 1").font(.system(size: 9, weight: .semibold)).foregroundStyle(c(.attention))
                sidebarRow("Ship the release", badge: true, selected: false)
                Text("WORKING 1").font(.system(size: 9, weight: .semibold)).foregroundStyle(c(.secondaryText)).padding(.top, 3)
                sidebarRow("Fix the parser", working: true, selected: true)
                sidebarRow("Read the docs", selected: false)
                Spacer(minLength: 0)
            }.padding(8).frame(width: 150).background(c(.sidebar))
            Rectangle().fill(c(.border)).frame(width: 1)
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack { Text("Lead agent").bold().foregroundStyle(c(.text)); Text("2 min ago").foregroundStyle(c(.mutedText)) }
                        .font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(6).background(c(theme.raised))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Opened a pull request.").foregroundStyle(c(.text))
                        HStack(spacing: 4) { Text("See").foregroundStyle(c(.secondaryText)); Text("PR #42").underline().foregroundStyle(c(.link)) }
                        Text("let idea = \"hello\"").font(.system(.caption, design: .monospaced)).foregroundStyle(c(.text)).padding(3).background(c(theme.code))
                        Text("Build failed on main").foregroundStyle(c(.danger))
                    }.font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(6).background(c(theme.surface))
                }.clipShape(RoundedRectangle(cornerRadius: 6)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(c(.border)))
                HStack(spacing: 6) {
                    Text("Reply…").font(.caption).foregroundStyle(c(.mutedText)).frame(maxWidth: .infinity, alignment: .leading).padding(5)
                        .background(c(theme.surface), in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(c(.focus), lineWidth: 1.5))
                    Text("Send").font(.caption.weight(.semibold)).foregroundStyle(c(WorkspaceTheme.label(on: theme.accent))).padding(.horizontal, 8).padding(.vertical, 4)
                        .background(c(theme.accent), in: RoundedRectangle(cornerRadius: 5))
                }
                HStack(spacing: 0) {
                    Text("$ ").foregroundStyle(c(theme.foreground))
                    ForEach(Array((theme.terminalPalette ?? []).dropFirst().prefix(6).enumerated()), id: \.offset) { Text("■").foregroundStyle(c($0.element)) }
                    Text(" ready_").foregroundStyle(c(theme.foreground))
                }.font(.system(.caption, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).padding(6).background(c(theme.terminal), in: RoundedRectangle(cornerRadius: 5))
            }.padding(8).background(c(theme.background))
        }.frame(height: 190).clipShape(RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(c(.border)))
            .accessibilityElement(children: .ignore).accessibilityLabel("Preview of " + theme.title)
    }
    private func sidebarRow(_ title: String, badge: Bool = false, working: Bool = false, selected: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "folder").font(.system(size: 9)).foregroundStyle(c(.secondaryText))
            Text(title).font(.caption).foregroundStyle(c(.text)).lineLimit(1)
            Spacer(minLength: 2)
            if working { Circle().fill(c(.working)).frame(width: 6, height: 6) }
            if badge { Text("1").font(.system(size: 9, weight: .bold)).foregroundStyle(c(WorkspaceTheme.label(on: theme.color(.needsYouBadge)))).padding(.horizontal, 5).background(Capsule().fill(c(.needsYouBadge))) }
        }.padding(.horizontal, 5).padding(.vertical, 3).background(selected ? c(.selection) : .clear, in: RoundedRectangle(cornerRadius: 5))
    }
}

/// Every theme as a small live preview, dark ones then light ones (#262). The tiles come
/// from the theme list, and each draws `ThemePreview` in its own colors, so a new
/// built-in, custom or file theme appears here with a preview and no change to this view.
/// With keyboard focus, the arrow keys move the choice as they would in a radio group.
struct ThemeGalleryView: View {
    let themes: [WorkspaceTheme]
    let selected: String
    let choose: (String) -> Void
    @FocusState private var focused: Bool
    @State private var columns = 3
    private static let spacing: CGFloat = 10
    /// As many tiles as fit, each wide enough for its preview and a theme's name.
    static func columns(fitting width: CGFloat) -> Int { max(2, Int((width + spacing) / (160 + spacing))) }
    var body: some View {
        let gallery = ThemeGallery(themes, columns: columns)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(gallery.groups) { group in
                Text(group.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.top, group.id == gallery.groups.first?.id ? 0 : 6)
                    .accessibilityAddTraits(.isHeader)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing, alignment: .top), count: columns), alignment: .leading, spacing: Self.spacing) {
                    ForEach(group.themes) { theme in tile(theme) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { columns = Self.columns(fitting: $0) }
        .padding(4)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            let move: ThemeGallery.Move? = switch direction {
            case .left: .left
            case .right: .right
            case .up: .up
            case .down: .down
            @unknown default: nil
            }
            if let move, let id = gallery.theme(after: selected, move) { choose(id) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Themes")
    }
    private func tile(_ theme: WorkspaceTheme) -> some View {
        let isSelected = theme.id == selected
        let ring = isSelected ? (focused ? Color(nsColor: .keyboardFocusIndicatorColor) : Color.accentColor) : Color.secondary.opacity(0.3)
        return Button { choose(theme.id); focused = true } label: {
            VStack(alignment: .leading, spacing: 6) {
                ThemeThumbnail(theme: theme)
                HStack(spacing: 5) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    Text(theme.title).lineLimit(1).minimumScaleFactor(0.85).truncationMode(.tail)
                    if let source = ThemeGallery.source(of: theme) {
                        Text(source).font(.caption2).foregroundStyle(.secondary)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .overlay(Capsule().stroke(Color.secondary.opacity(0.5), lineWidth: 0.5))
                    }
                }.font(.callout)
            }
            .padding(6)
            .background(isSelected ? Color.accentColor.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ring, lineWidth: isSelected ? (focused ? 3 : 2) : 1))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .help(theme.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(theme.title)
        .accessibilityValue((isSelected ? "Selected, " : "") + ThemeGallery.accessibilityDetail(of: theme))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("theme-" + theme.id)
    }
}

/// `ThemePreview` drawn at its full size and scaled down to fit the tile, so the
/// thumbnail is the same picture as the larger preview, in the theme's own colors.
private struct ThemeThumbnail: View {
    let theme: WorkspaceTheme
    static let size = CGSize(width: 440, height: 190)
    var body: some View {
        Color.clear
            .aspectRatio(Self.size.width / Self.size.height, contentMode: .fit)
            .overlay(alignment: .topLeading) {
                GeometryReader { proxy in
                    ThemePreview(theme: theme)
                        .frame(width: Self.size.width, height: Self.size.height)
                        .scaleEffect(proxy.size.width / Self.size.width, anchor: .topLeading)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Keep color selection inside the editor; no separate app-modal color panel.
private struct ThemeColorPicker: View {
    let title: String
    @Binding var hex: String
    @State private var showing = false
    private var rgb: UInt32 { UInt32(WorkspaceTheme.normalizedHex(hex) ?? "000000", radix: 16) ?? 0 }
    private func channel(_ shift: UInt32) -> Binding<Double> {
        Binding(get: { Double((rgb >> shift) & 255) }, set: { value in
            let channel = UInt32(min(255, max(0, value.rounded())))
            let changed = (rgb & ~(255 << shift)) | (channel << shift)
            hex = String(format: "%06x", changed)
        })
    }
    var body: some View {
        Button { showing.toggle() } label: {
            RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: NSColor(themeHex: WorkspaceTheme.normalizedHex(hex) ?? "000000")))
                .frame(width: 34, height: 20).overlay(RoundedRectangle(cornerRadius: 4).stroke(.gray))
        }.accessibilityLabel(title + " color").help("Choose " + title.lowercased())
            .popover(isPresented: $showing) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(title).font(.headline)
                    component("Red", shift: 16)
                    component("Green", shift: 8)
                    component("Blue", shift: 0)
                    HStack { Text("#" + hex.uppercased()).font(.system(.body, design: .monospaced)); Spacer(); Button("Done") { showing = false } }
                }.padding(16).frame(width: 280)
            }
    }
    private func component(_ name: String, shift: UInt32) -> some View {
        HStack {
            Text(name).frame(width: 42, alignment: .leading)
            Slider(value: channel(shift), in: 0...255, step: 1).accessibilityLabel(title + " " + name.lowercased())
            Text(String(Int(channel(shift).wrappedValue))).monospacedDigit().frame(width: 28, alignment: .trailing)
        }
    }
}

struct FontSizeSettings: View {
    let model: Coordinator
    var body: some View {
        Section {
            PointStepper(title: "Discussion font size", value: Binding(get: { model.view.state.settings.discussionTextSize }, set: { model.state.settings.discussionFontSize = $0 }), range: 10...28, step: 1)
            PointStepper(title: "Terminal font size", value: Binding(get: { model.view.state.settings.terminalTextSize }, set: { model.state.settings.terminalFontSize = $0 }), range: 10...28, step: 1)
        } header: { Text("Text size").id("textSize") } footer: { SettingsNote("Applies immediately to discussions, editors, open terminals and agent panels.") }
    }
}

struct DiscussionWidthSettings: View {
    let model: Coordinator
    var body: some View {
        Section {
            PointStepper(title: "Discussion maximum width", value: Binding(get: { model.view.state.settings.discussionWidth }, set: { model.state.settings.discussionMaxWidth = $0 }), range: 480...1600, step: 20)
        } header: { Text("Discussion layout").id("discussionLayout") } footer: { SettingsNote("Goal discussions stay centered and shrink to fit narrower panels. Default: 860 points.") }
    }
}

private struct PointStepper: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>, step: Double
    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                Text("\(Int(value)) pt").monospacedDigit().foregroundStyle(.secondary)
                Stepper(title, value: $value, in: range, step: step).labelsHidden().accessibilityValue("\(Int(value)) points")
            }
        }
    }
}

/// The themes folder (#207): where agents write theme files, and any that didn't load.
private struct ThemeFilesInfo: View {
    let files: ThemeFiles
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("Themes folder") {
                HStack {
                    Button("Copy README Path") {
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(files.readme.path, forType: .string)
                    }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([files.readme]) }
                }
            }
            ForEach(files.errors.keys.sorted(), id: \.self) { name in
                Text(name + ": " + (files.errors[name] ?? "")).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
