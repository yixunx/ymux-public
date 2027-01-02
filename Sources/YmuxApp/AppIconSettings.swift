import AppKit
import SwiftUI
import YmuxCore

@MainActor enum AppIconController {
    private static var images: [AppIconDesign: NSImage] = [:]

    static func image(for design: AppIconDesign) -> NSImage? {
        if let image = images[design] { return image }
        guard let url = Bundle.main.url(forResource: design.resourceName, withExtension: "icns"),
              let image = NSImage(contentsOf: url) else { return nil }
        images[design] = image
        return image
    }

    static func restore(_ settings: YmuxCore.Settings) {
        guard let image = image(for: settings.appIconDesign) ?? image(for: .paper) else { return }
        NSApp.applicationIconImage = image
    }

    static func select(_ design: AppIconDesign, model: Coordinator) throws {
        guard let image = image(for: design) else {
            throw YmuxError.message("The \(design.title) icon could not be loaded. Reinstall ymux to restore its bundled icons.")
        }
        let previous = model.state.settings.appIcon
        model.state.settings.appIcon = design.rawValue
        do {
            try model.persist()
            NSApp.applicationIconImage = image
        } catch {
            model.state.settings.appIcon = previous
            throw error
        }
    }
}

struct AppIconSettings: View {
    let model: Coordinator
    var body: some View {
        let current = model.view.state.settings.appIconDesign
        Section {
            HStack(spacing: 12) {
                ForEach(AppIconDesign.allCases) { design in
                    let selected = current == design
                    Button {
                        do { try AppIconController.select(design, model: model) }
                        catch { model.ui.errorMessage = error.localizedDescription }
                    } label: {
                        VStack(spacing: 6) {
                            if let image = AppIconController.image(for: design) {
                                Image(nsImage: image).resizable().interpolation(.high).frame(width: 64, height: 64)
                            }
                            HStack(spacing: 5) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                Text(design == .paper ? "Paper (default)" : "Monogram")
                            }.font(.callout)
                        }
                        .frame(width: 140).padding(.vertical, 10)
                        .background(selected ? Color.accentColor.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? Color.accentColor : Color.secondary.opacity(0.3)))
                        .contentShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Use " + design.title + " icon")
                    .accessibilityValue(selected ? "Selected" : "Not selected")
                    .accessibilityIdentifier("app-icon-" + design.rawValue)
                }
            }
        } header: { Text("App icon").id("appIcon") } footer: {
            SettingsNote("Changes the running app’s Dock icon and remembers your choice. Finder uses Paper. Dev and Preview use orange variants.")
        }
    }
}
