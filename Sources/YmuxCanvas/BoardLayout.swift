import Foundation
import CoreGraphics

/// What the user arranged on a canvas. Auto-layout supplies every position the
/// user hasn't pinned; frames and notes exist only because the user made them.
public struct CanvasBoard: Codable, Equatable {
    public var pins: [String: CGPoint] = [:]
    public var frames: [BoardFrame] = []
    public var notes: [BoardNote] = []
    public init() {}
}
public struct BoardFrame: Codable, Equatable, Identifiable {
    public var id = UUID().uuidString
    public var title: String
    public var rect: CGRect
    public init(title: String, rect: CGRect) { self.title = title; self.rect = rect }
}
public struct BoardNote: Codable, Equatable, Identifiable {
    public var id = UUID().uuidString
    public var text: String
    public var rect: CGRect
    public init(text: String, rect: CGRect) { self.text = text; self.rect = rect }
}

public enum BoardLayout {
    public static let card = CGSize(width: 260, height: 112)
    public static let gap = CGSize(width: 36, height: 56)

    /// A tidy tree: parents centred over their reports; a run of leaf reports
    /// wraps into rows of three so wide teams stay compact.
    public static func tree(_ ids: [String], parent: (String) -> String?, origin: CGPoint = .zero) -> (positions: [String: CGPoint], bounds: CGRect) {
        let set = Set(ids)
        var children: [String: [String]] = [:]
        var roots: [String] = []
        for id in ids {
            if let p = parent(id), set.contains(p), p != id { children[p, default: []].append(id) } else { roots.append(id) }
        }
        var sizes: [String: CGSize] = [:]
        func leafGrid(_ kids: [String]) -> Bool { kids.count > 3 && kids.allSatisfy { children[$0] == nil } }
        func measure(_ id: String, _ seen: Set<String>) -> CGSize {
            guard !seen.contains(id) else { return card }
            let kids = children[id] ?? []
            var size = card
            if !kids.isEmpty {
                let inner: CGSize
                if leafGrid(kids) {
                    let rows = CGFloat((kids.count + 2) / 3)
                    inner = CGSize(width: 3 * card.width + 2 * gap.width, height: rows * card.height + (rows - 1) * gap.height * 0.5)
                } else {
                    let parts = kids.map { measure($0, seen.union([id])) }
                    inner = CGSize(width: parts.map(\.width).reduce(0, +) + CGFloat(parts.count - 1) * gap.width, height: parts.map(\.height).max() ?? 0)
                }
                size = CGSize(width: max(card.width, inner.width), height: card.height + gap.height + inner.height)
            }
            sizes[id] = size
            return size
        }
        var positions: [String: CGPoint] = [:]
        func place(_ id: String, left: CGFloat, top: CGFloat, _ seen: Set<String>) {
            guard !seen.contains(id) else { return }
            let size = sizes[id] ?? card
            positions[id] = CGPoint(x: left + size.width / 2, y: top + card.height / 2)
            let kids = children[id] ?? []
            guard !kids.isEmpty else { return }
            let childTop = top + card.height + gap.height
            if leafGrid(kids) {
                let width = 3 * card.width + 2 * gap.width
                let start = left + (size.width - width) / 2
                for (i, kid) in kids.enumerated() {
                    positions[kid] = CGPoint(x: start + CGFloat(i % 3) * (card.width + gap.width) + card.width / 2,
                                             y: childTop + CGFloat(i / 3) * (card.height + gap.height * 0.5) + card.height / 2)
                }
            } else {
                let total = kids.map { sizes[$0]?.width ?? card.width }.reduce(0, +) + CGFloat(kids.count - 1) * gap.width
                var x = left + (size.width - total) / 2
                for kid in kids { place(kid, left: x, top: childTop, seen.union([id])); x += (sizes[kid]?.width ?? card.width) + gap.width }
            }
        }
        var x = origin.x
        for root in roots {
            let size = measure(root, [])
            place(root, left: x, top: origin.y, [])
            x += size.width + gap.width * 2
        }
        // Members of a reporting cycle have no root; place them as roots of their own.
        for id in ids where positions[id] == nil {
            children[id] = nil
            let size = measure(id, [])
            place(id, left: x, top: origin.y, [])
            x += size.width + gap.width * 2
        }
        return (positions, bounds(of: positions))
    }

    public static func bounds(of positions: [String: CGPoint]) -> CGRect {
        positions.values.reduce(CGRect.null) { $0.union(CGRect(x: $1.x - card.width / 2, y: $1.y - card.height / 2, width: card.width, height: card.height)) }
    }
}
