import Foundation
import YmuxProtocol

/// Typesets LaTeX math in rendered Markdown (#317). Core only finds the math; the renderer
/// (KaTeX in JavaScriptCore, `YmuxMac/KaTeX.swift`) is injected by the Mac app, so pages keep
/// their JavaScript off. Without one (Linux, the probe, tests that don't set it) Markdown
/// renders exactly as before.
public struct MathRenderer: Sendable {
    /// Names the renderer and its version; part of the Markdown cache key.
    public var id: String
    /// CSS that pages add to their own (fonts from `fontSource`).
    public var stylesheet: String
    /// The Content-Security-Policy source the stylesheet's fonts load from.
    public var fontSource: String
    /// HTML for one expression, in display or inline style, or nil when it doesn't parse.
    public var render: @Sendable (_ tex: String, _ display: Bool) -> String?
    public init(id: String, stylesheet: String, fontSource: String, render: @escaping @Sendable (_ tex: String, _ display: Bool) -> String?) {
        self.id = id; self.stylesheet = stylesheet; self.fontSource = fontSource; self.render = render
    }
}

public enum LedgerMath {
    /// The app's renderer, set once at launch before anything renders.
    nonisolated(unsafe) public static var renderer: MathRenderer?
    /// Replaces `renderer` within a task (tests).
    @TaskLocal public static var override: MathRenderer?
    public static var current: MathRenderer? { override ?? renderer }

    /// What a page adds to its `<style>` and its Content-Security-Policy; empty without a renderer.
    public static var pageStyle: String { current.map { $0.stylesheet } ?? "" }
    public static var fontPolicy: String { current.map { "; font-src " + $0.fontSource } ?? "" }

    public typealias Span = MarkdownMath.Span

    public static func spans(in line: String) -> [Span] { MarkdownMath.spans(in: line) }
    public static func block(_ lines: [String], at start: Int) -> (tex: String, next: Int)? {
        MarkdownMath.block(lines, at: start)
    }
}
