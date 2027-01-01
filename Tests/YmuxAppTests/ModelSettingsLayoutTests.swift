import AppKit
import SwiftUI
import XCTest
@testable import YmuxCore
@testable import YmuxApp

final class ModelSettingsLayoutTests: XCTestCase {
    @MainActor func testPanelDefaultsStayAlignedAcrossProviders() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Coordinator(directory: root)
        defer { model.flushSaves() }
        let selection = SettingsSelection()
        let settings = ModelSettings(model: model, selection: selection)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: settings.panelDefault.environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }

        // The Settings sidebar and grouped form insets leave 480 pt at minimum width and 560 pt by default.
        for width in [480, 560] {
            window.setContentSize(NSSize(width: width, height: 100))
            var firstPicker: NSRect?
            for provider in AgentProvider.allCases {
                selection.modelProvider = provider
                host.rootView = settings.panelDefault.environment(\.accessibilityEnabled, true)
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(settings.allowedModelsFooter.text, "Enabled combinations are offered to you and to goal owners and managers when they create sessions. Existing sessions keep their choice.")
                var texts: [String: NSRect] = [:]
                func visit(_ node: AnyObject) {
                    if let object = node as? NSObject, object.responds(to: NSSelectorFromString("accessibilityValue")),
                       let value = object.value(forKey: "accessibilityValue") as? String {
                        texts[value] = node.accessibilityFrame?()
                    }
                    for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
                }
                visit(host)
                let picker = WorkspaceKeyboard.descendants(host).compactMap { $0 as? NSSegmentedControl }.first
                let hint = "Switch views from the agent’s ••• menu."
                if provider == .agy {
                    XCTAssertNil(picker)
                    XCTAssertNil(texts[hint])
                    continue
                }
                XCTAssertNotNil(texts[hint])
                let label = "New \(provider.title) agents open in"
                let title = try XCTUnwrap(texts[label])
                let control = try XCTUnwrap(picker)
                let frame = window.convertToScreen(control.convert(control.bounds, to: nil))
                XCTAssertGreaterThanOrEqual(title.width, NSHostingView(rootView: Text(label)).fittingSize.width - 1)
                XCTAssertLessThanOrEqual(title.height, frame.height)
                XCTAssertLessThan(title.maxX, frame.minX)
                XCTAssertEqual(title.midY, frame.midY, accuracy: 1)
                if let firstPicker { XCTAssertEqual(frame, firstPicker, provider.title) }
                else { firstPicker = frame }
            }
        }
    }
}
