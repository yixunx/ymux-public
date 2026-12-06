import Foundation
import YmuxCanvas

/// Boards live next to the app's data, separate from session state, so the
/// arrangement never affects agents or the established interface.
@MainActor final class CanvasBoards: ObservableObject {
    static let shared = CanvasBoards()
    @Published private(set) var boards: [String: CanvasBoard] = [:]
    private let url = AppData.directory.appendingPathComponent("canvas-boards.json")
    private init() {
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([String: CanvasBoard].self, from: data) { boards = saved }
    }
    func board(_ key: String) -> CanvasBoard { boards[key] ?? CanvasBoard() }
    func update(_ key: String, _ change: (inout CanvasBoard) -> Void) {
        var board = self.board(key); change(&board)
        guard board != boards[key] else { return }
        boards[key] = board
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(boards).write(to: url, options: .atomic)
        } catch { NSLog("ymux: could not save canvas boards: \(error.localizedDescription)") }
    }
}
