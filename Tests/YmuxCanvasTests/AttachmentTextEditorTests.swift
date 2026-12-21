import AppKit
import SwiftUI
import XCTest
@testable import YmuxCanvas

@MainActor final class AttachmentTextEditorTests: XCTestCase {
    func testAttachmentReplacesSelectionAndUndoRestoresText() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let view = AttachmentTextView(frame: window.contentView!.bounds)
        view.isRichText = false; view.allowsUndo = true
        window.contentView?.addSubview(view); window.makeFirstResponder(view)
        view.string = "before SELECT after"; view.setSelectedRange(NSRange(location: 7, length: 6))
        view.attachmentPaste = { _ in "![Image](assets/test.png)" }
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        XCTAssertTrue(view.pasteAttachments(from: board))
        XCTAssertEqual(view.string, "before ![Image](assets/test.png)\n after")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "before SELECT after")
    }
    func testOrdinaryTextFallsThroughAndFailurePreservesSelection() {
        let view = AttachmentTextView()
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        board.setString("plain text", forType: .string)
        view.string = "keep me"; view.setSelectedRange(NSRange(location: 0, length: 4))
        view.attachmentPaste = { _ in nil }
        XCTAssertFalse(view.pasteAttachments(from: board))
        view.attachmentPaste = { _ in throw NSError(domain: "fixture", code: 1) }
        XCTAssertTrue(view.pasteAttachments(from: board))
        XCTAssertEqual(view.string, "keep me")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 4))
    }
    /// #325: a drop of files or an image goes through the same import as a paste, at the
    /// drop point; text drops and files the import declines stay NSTextView's.
    func testDroppedFilesAndImagesGoThroughTheAttachmentImport() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let view = AttachmentTextView(frame: window.contentView!.bounds)
        view.isRichText = false; view.allowsUndo = true
        window.contentView?.addSubview(view)
        XCTAssertFalse(view.acceptableDragTypes.contains(.png), "no import, no image drops")
        var imported: [NSPasteboard] = []
        view.attachmentPaste = { paste in imported.append(paste.board); return paste.board.availableType(from: [.fileURL, .png]) == nil ? nil : "[notes.txt](assets/x/notes.txt)" }
        XCTAssertTrue(Set(view.acceptableDragTypes).isSuperset(of: [.fileURL, .png, .tiff]), "\(view.acceptableDragTypes)")
        view.string = "before after"

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-drop-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        board.clearContents(); board.writeObjects([file as NSURL])
        let drop = FakeDrop(board, at: .zero)
        XCTAssertEqual(view.draggingUpdated(drop), .copy)
        XCTAssertTrue(view.dropAttachments(from: board, at: 7))
        XCTAssertEqual(view.string, "before [notes.txt](assets/x/notes.txt)\nafter", "the link, not the file's path")
        XCTAssertTrue(imported.last === board)
        XCTAssertTrue(window.firstResponder === view, "the drop focuses the box")

        // Through the drag operation itself: the import runs, the path isn't inserted.
        view.string = ""
        XCTAssertTrue(view.performDragOperation(drop))
        XCTAssertEqual(view.string, "[notes.txt](assets/x/notes.txt)\n")
        XCTAssertFalse(view.string.contains(file.path))

        // A failed import beeps and leaves the text alone; it never falls back to the path.
        view.attachmentPaste = { _ in throw NSError(domain: "fixture", code: 1) }
        XCTAssertTrue(view.performDragOperation(drop))
        XCTAssertEqual(view.string, "[notes.txt](assets/x/notes.txt)\n")

        // Plain text isn't an attachment: the import isn't asked.
        let text = NSPasteboard.withUniqueName(); defer { text.releaseGlobally() }
        text.clearContents(); text.setString("words", forType: .string)
        imported = []
        view.attachmentPaste = { paste in imported.append(paste.board); return nil }
        _ = view.performDragOperation(FakeDrop(text, at: .zero))
        XCTAssertTrue(imported.isEmpty)
        XCTAssertFalse(view.dropAttachments(from: text, at: 0))
    }
    func testShiftTabMovesFocusToPreviousKeyView() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let title = NSTextField(frame: NSRect(x: 0, y: 170, width: 300, height: 24))
        let view = AttachmentTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 160))
        window.contentView?.addSubview(title); window.contentView?.addSubview(view)
        title.nextKeyView = view; view.nextKeyView = title
        window.makeFirstResponder(view); view.string = "body"
        view.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        XCTAssertEqual(view.string, "body")
        XCTAssertTrue(window.firstResponder === title.currentEditor() || window.firstResponder === title)
        // Tab still indents Markdown in the body (#132 asks only for the way back).
        window.makeFirstResponder(view); view.setSelectedRange(NSRange(location: 0, length: 0))
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.string, "\tbody")
    }
    func testEscapeLeavesTheEditorUnlessAnInputMethodIsComposing() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let view = AttachmentTextView(frame: window.contentView!.bounds)
        window.contentView?.addSubview(view); window.makeFirstResponder(view)
        var escapes = 0
        view.escape = { escapes += 1; return true }
        view.string = "draft"
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(escapes, 1)
        XCTAssertEqual(view.string, "draft", "Esc keeps the draft")
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(escapes, 1, "the composition keeps Esc")
        view.unmarkText(); view.escape = nil
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(escapes, 1, "without a handler Esc keeps its text-view behaviour")
    }
    func testPickerInsertsAtTheEditorsSelection() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let handle = AttachmentTextEditor.Handle()
        let host = NSHostingView(rootView: AttachmentTextEditor(text: .constant("before SELECT after"), focused: .constant(false),
                                                                handle: handle, attachmentPaste: { _ in nil }))
        host.frame = window.contentView!.bounds
        window.contentView?.addSubview(host)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        func findEditor(_ view: NSView) -> AttachmentTextView? {
            (view as? AttachmentTextView) ?? view.subviews.lazy.compactMap(findEditor).first
        }
        guard let editor = findEditor(host) else { XCTFail("Couldn't find the mounted editor"); return }
        editor.setSelectedRange(NSRange(location: 7, length: 6))
        XCTAssertTrue(handle.insertAttachment("`/tmp/large report.txt`"))
        XCTAssertEqual(editor.string, "before `/tmp/large report.txt`\n after")
    }
    /// A dictation app's text (#428) goes in at the cursor, into the draft, and undoes as one step.
    func testDictatedTextGoesInAtTheCursorAndReachesTheBinding() {
        final class Model: ObservableObject { @Published var text = "Draft: . Thanks"; @Published var focused = false }
        struct Host: View {
            @ObservedObject var model: Model
            let handle: AttachmentTextEditor.Handle
            var body: some View { AttachmentTextEditor(text: $model.text, focused: $model.focused, handle: handle, attachmentPaste: { _ in nil }) }
        }
        let model = Model(), handle = AttachmentTextEditor.Handle(), other = AttachmentTextEditor.Handle()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: Host(model: model, handle: handle))
        host.frame = window.contentView!.bounds
        window.contentView?.addSubview(host)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        func findEditor(_ view: NSView) -> AttachmentTextView? {
            (view as? AttachmentTextView) ?? view.subviews.lazy.compactMap(findEditor).first
        }
        guard let editor = findEditor(host) else { XCTFail("Couldn't find the mounted editor"); return }
        XCTAssertTrue(handle.owns(editor)); XCTAssertFalse(other.owns(editor)); XCTAssertFalse(handle.owns(nil))
        XCTAssertFalse(other.insertAtCursor("lost"), "a handle without an editor")
        editor.setSelectedRange(NSRange(location: 7, length: 0))
        XCTAssertTrue(handle.insertAtCursor("ship it on Friday"))
        XCTAssertEqual(editor.string, "Draft: ship it on Friday. Thanks")
        XCTAssertEqual(model.text, "Draft: ship it on Friday. Thanks", "the draft binding has the text, so a send sends it")
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, "Draft: . Thanks")
        editor.isEditable = false
        XCTAssertFalse(handle.insertAtCursor("x"), "a read-only editor")
    }
    func testSettingTheFocusBindingMakesTheEditorFirstResponder() {
        final class Model: ObservableObject { @Published var text = ""; @Published var focused = false }
        struct Host: View {
            @ObservedObject var model: Model
            var body: some View { AttachmentTextEditor(text: $model.text, focused: $model.focused, attachmentPaste: { _ in nil }) }
        }
        let model = Model()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        let host = NSHostingView(rootView: Host(model: model))
        host.frame = NSRect(x: 0, y: 30, width: 300, height: 160)
        window.contentView?.addSubview(field); window.contentView?.addSubview(host)
        window.makeFirstResponder(field)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(window.firstResponder is AttachmentTextView)
        model.focused = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(window.firstResponder is AttachmentTextView)
        // Losing focus reports back, and the binding can take it again.
        window.makeFirstResponder(field)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(model.focused)
        model.focused = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(window.firstResponder is AttachmentTextView)
    }
}

/// A drag for `performDragOperation`: only its pasteboard and location matter.
private final class FakeDrop: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingLocation: NSPoint
    init(_ board: NSPasteboard, at point: NSPoint) { draggingPasteboard = board; draggingLocation = point }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
