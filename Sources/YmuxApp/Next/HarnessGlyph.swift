import YmuxCore
import SwiftUI

/// A harness's mark on a 24-unit grid. Identity is shape only: it takes the ink around it.
struct HarnessGlyph: Shape {
    let provider: AgentProvider

    // Cache the boolean path operations once, even when many tabs use the same mark.
    private static let paths = Dictionary(uniqueKeysWithValues: AgentProvider.allCases.map { ($0, mark($0)) })

    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        let transform = CGAffineTransform(translationX: rect.midX - 12 * s, y: rect.midY - 12 * s)
        return Self.paths[provider, default: Path()].applying(transform.scaledBy(x: s, y: s))
    }

    private static func mark(_ provider: AgentProvider) -> Path {
        var p = Path()
        switch provider {
        case .codex:
            p.addEllipse(in: CGRect(x: 4, y: 4, width: 16, height: 16))
            for i in 0..<6 {
                let a = Double(i) * .pi / 3
                p.addEllipse(in: CGRect(x: 12 + 6.2 * sin(a) - 5.3, y: 12 - 6.2 * cos(a) - 5.3, width: 10.6, height: 10.6))
            }
            var prompt = Path()
            prompt.move(to: .init(x: 7.6, y: 9))
            prompt.addLine(to: .init(x: 10.4, y: 12))
            prompt.addLine(to: .init(x: 7.6, y: 15))
            prompt.move(to: .init(x: 12.8, y: 15))
            prompt.addLine(to: .init(x: 16.6, y: 15))
            p = p.normalized(eoFill: false).subtracting(prompt.strokedPath(.init(lineWidth: 1.9, lineCap: .round, lineJoin: .round)))
        case .claude:
            for i in 0..<8 {
                let a = Double(i) * .pi / 4, r = i.isMultiple(of: 2) ? 10.6 : 9.4
                p.move(to: .init(x: 12, y: 12))
                p.addLine(to: .init(x: 12 + r * sin(a), y: 12 - r * cos(a)))
            }
            p = p.strokedPath(.init(lineWidth: 2.1, lineCap: .round))
        case .agy:
            p.move(to: .init(x: 2.6, y: 20.2))
            p.addCurve(to: .init(x: 12, y: 4.2), control1: .init(x: 8.2, y: 18.6), control2: .init(x: 7.6, y: 4.2))
            p.addCurve(to: .init(x: 21.4, y: 20.2), control1: .init(x: 16.4, y: 4.2), control2: .init(x: 15.8, y: 18.6))
            p = p.strokedPath(.init(lineWidth: 3.6, lineCap: .round))
        case .pi:
            p.move(to: .init(x: 3.4, y: 5.4))
            p.addLine(to: .init(x: 20.6, y: 5.4))
            for x in [8.0, 16.0] { p.move(to: .init(x: x, y: 5.4)); p.addLine(to: .init(x: x, y: 20)) }
            p = p.strokedPath(.init(lineWidth: 3.4, lineCap: .square))
        }
        return p
    }
}
