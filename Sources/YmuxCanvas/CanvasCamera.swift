import Foundation
import CoreGraphics

/// Session positions are world-space centers; the camera maps them into viewport points.
public struct CanvasCamera: Equatable {
    public static let zoomRange: ClosedRange<CGFloat> = 0.15...2.5
    public var offset: CGPoint
    public private(set) var zoom: CGFloat
    public init(offset: CGPoint = .zero, zoom: CGFloat = 1) {
        self.offset = offset
        self.zoom = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, zoom))
    }
    public func screen(_ world: CGPoint) -> CGPoint {
        CGPoint(x: world.x * zoom + offset.x, y: world.y * zoom + offset.y)
    }
    public func world(_ screen: CGPoint) -> CGPoint {
        CGPoint(x: (screen.x - offset.x) / zoom, y: (screen.y - offset.y) / zoom)
    }
    public mutating func pan(by delta: CGSize) {
        offset.x += delta.width; offset.y += delta.height
    }
    public mutating func zoom(to value: CGFloat, at anchor: CGPoint) {
        let fixed = world(anchor)
        zoom = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, value))
        offset = CGPoint(x: anchor.x - fixed.x * zoom, y: anchor.y - fixed.y * zoom)
    }
    /// AppKit wheel deltas: positive scrolls up, negative scrolls down.
    public mutating func zoomWheel(deltaY: CGFloat, at anchor: CGPoint) {
        zoom(to: zoom * exp(deltaY * 0.01), at: anchor)
    }
    public mutating func center(on point: CGPoint, viewport: CGSize) {
        offset = CGPoint(x: viewport.width / 2 - point.x * zoom, y: viewport.height / 2 - point.y * zoom)
    }
    public mutating func fit(_ bounds: CGRect, viewport: CGSize, padding: CGFloat = 40) {
        guard !bounds.isNull, bounds.width > 0, bounds.height > 0, viewport.width > 0, viewport.height > 0 else { return }
        let scale = min(max(1, viewport.width - 2 * padding) / bounds.width,
                        max(1, viewport.height - 2 * padding) / bounds.height)
        zoom = min(1, max(Self.zoomRange.lowerBound, scale))
        center(on: CGPoint(x: bounds.midX, y: bounds.midY), viewport: viewport)
    }
}
