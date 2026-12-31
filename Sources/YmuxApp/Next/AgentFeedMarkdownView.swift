import AppKit
import SwiftUI
import YmuxCore

// MARK: - Markdown AttributedString Builder & Cache

@MainActor final class FeedMarkdownCache {
    static let shared = FeedMarkdownCache()

    enum Mode: Hashable { case assistant, prompt, preview }

    struct Key: Hashable {
        let mode: Mode
        let syntax: [String: String]?
        let text: String
        let fontSize: Int // tenths of pt
        let themeKey: String
        let highlight: String
    }

    enum RenderedSegment {
        case prose(NSAttributedString)
        case codeBlock(language: String?, code: String)
    }

    private var entries: [Key: [RenderedSegment]] = [:]
    private var order: [Key] = []
    private let maxEntries = 256

    /// The TextKit view and the segment cache must agree about color changes.
    /// A panel shares its theme ID with the page, including after live edits.
    func render(
        for text: String,
        parsed: [FeedMarkdown.Segment],
        mode: Mode = .assistant,
        strongInk: String? = nil,
        fontSize: CGFloat,
        theme: WorkspaceTheme,
        highlightQuery: String
    ) -> (identity: Int, segments: [RenderedSegment]) {
        let q = highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let themeKey = [
            theme.id, theme.background, theme.surface, theme.code,
            theme.color(.text), theme.color(.secondaryText),
            theme.color(.mutedText), theme.color(.link), theme.color(.attention), theme.color(.selection),
            strongInk ?? ""
        ].joined(separator: "|")
        let key = Key(
            mode: mode,
            syntax: theme.syntax,
            text: text,
            fontSize: Int((fontSize * 10).rounded()),
            themeKey: themeKey,
            highlight: q.lowercased()
        )
        if let hit = entries[key] {
            return (key.hashValue, hit)
        }
        let rendered: [RenderedSegment] = parsed.map { seg in
            switch seg {
            case .prose(let blocks):
                return .prose(Self.buildAttributedString(
                    blocks: blocks,
                    fontSize: fontSize,
                    theme: theme,
                    prompt: mode != .assistant,
                    strongInk: strongInk,
                    highlightQuery: q
                ))
            case .codeBlock(let lang, let code):
                return .codeBlock(language: lang, code: code)
            }
        }
        if entries.count >= maxEntries, let evicted = order.first {
            order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        entries[key] = rendered
        order.append(key)
        return (key.hashValue, rendered)
    }

    static func buildAttributedString(
        blocks: [FeedMarkdown.Block],
        fontSize: CGFloat,
        theme: WorkspaceTheme,
        prompt: Bool,
        strongInk: String?,
        highlightQuery: String
    ) -> NSAttributedString {
        let textColor = NSColor(themeHex: theme.color(.text))
        let secondaryColor = NSColor(themeHex: theme.color(.secondaryText))
        let mutedColor = NSColor(themeHex: theme.color(.mutedText))
        let linkColor = NSColor(themeHex: theme.color(.link))
        func ink(_ token: String) -> NSColor { NSColor(themeHex: theme.syntax?[token] ?? theme.color(.text)) }
        let codeColor = ink("string"), titleColor = ink("title"), bulletColor = ink("bullet")
        let strongColor = strongInk.map { NSColor(themeHex: $0) } ?? textColor
        let highlightBg = NSColor(themeHex: theme.color(.attention)).withAlphaComponent(0.38)

        let bodyFont = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        let headingFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let inlineCodeFont = NSFont.monospacedSystemFont(ofSize: max(10, (fontSize * 0.89).rounded()), weight: .regular)
        let lineHeight = (fontSize * 1.55).rounded()
        let indentStep = (fontSize * 1.35).rounded()

        let result = NSMutableAttributedString()

        for (index, block) in blocks.enumerated() {
            if case .promptGap = block { continue }
            let isFirst = index == 0
            let isLast = index == blocks.count - 1
            let nextIsList: Bool = {
                guard index + 1 < blocks.count else { return false }
                if case .listItem = blocks[index + 1] { return true }
                return false
            }()

            let afterGap = index > 0 && blocks[index - 1] == .promptGap
            let previous = index - (afterGap ? 2 : 1)
            if previous >= 0, case .table = blocks[previous] {
                // Its last cell ended the line. Prompts use only source blank lines.
                if !prompt {
                    let gap = NSMutableParagraphStyle()
                    gap.maximumLineHeight = (fontSize * 0.6).rounded()
                    result.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 4), .paragraphStyle: gap]))
                }
            } else if !isFirst {
                result.append(NSAttributedString(string: "\n"))
            }

            let blockStart = result.length
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = lineHeight
            style.lineBreakMode = .byWordWrapping
            style.tailIndent = fontSize * 50

            switch block {
            case .paragraph(let inlines):
                style.paragraphSpacing = isLast ? 0 : (fontSize * 0.55).rounded()
                appendInlines(inlines, to: result, baseFont: bodyFont, codeFont: inlineCodeFont,
                              textColor: textColor, linkColor: linkColor, codeColor: codeColor,
                              strongColor: strongColor, tagColor: secondaryColor)

            case .heading(_, let inlines):
                style.paragraphSpacingBefore = isFirst ? 0 : (fontSize * 0.85).rounded()
                style.paragraphSpacing = isLast ? 0 : (fontSize * 0.30).rounded()
                appendInlines(inlines, to: result, baseFont: headingFont, codeFont: inlineCodeFont,
                              textColor: titleColor, linkColor: linkColor, codeColor: codeColor)

            case .listItem(_, _, let depth, let inlines), .promptList(_, let depth, let inlines):
                let marker: String
                switch block {
                case .promptList(let original, _, _): marker = original
                case .listItem(true, let ordinal, _, _): marker = "\(ordinal)."
                default: marker = "•"
                }
                let baseIndent = CGFloat(depth) * indentStep
                let markerWidth = max(indentStep, (marker as NSString).size(withAttributes: [.font: bodyFont]).width + 5)
                style.firstLineHeadIndent = baseIndent
                style.headIndent = baseIndent + markerWidth
                style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
                style.paragraphSpacing = isLast ? 0 : (nextIsList ? (fontSize * 0.22).rounded() : (fontSize * 0.55).rounded())
                result.append(NSAttributedString(string: marker + "\t", attributes: [.font: bodyFont, .foregroundColor: bulletColor]))
                let title: Bool
                if case .strong = inlines.first { title = inlines.count == 1 } else { title = false }
                appendInlines(inlines, to: result, baseFont: bodyFont, codeFont: inlineCodeFont,
                              textColor: textColor, linkColor: linkColor, codeColor: codeColor,
                              strongColor: title ? titleColor : strongColor)

            case .blockquote(let inlines):
                style.firstLineHeadIndent = 10
                style.headIndent = 14
                style.paragraphSpacing = isLast ? 0 : (fontSize * 0.55).rounded()
                result.append(NSAttributedString(string: "▍ ", attributes: [.font: bodyFont, .foregroundColor: secondaryColor]))
                appendInlines(inlines, to: result, baseFont: bodyFont, codeFont: inlineCodeFont,
                              textColor: secondaryColor, linkColor: linkColor, codeColor: codeColor)

            case .promptGap: continue
            case .table(let table):
                appendTable(table, to: result, endsText: isLast, bodyFont: bodyFont, headingFont: headingFont,
                            codeFont: inlineCodeFont, lineHeight: (fontSize * 1.4).rounded(),
                            textColor: textColor, linkColor: linkColor, codeColor: codeColor,
                            border: mutedColor.withAlphaComponent(0.35), headerBg: NSColor(themeHex: theme.surface))
                continue

            case .thematicBreak:
                style.paragraphSpacing = isLast ? 0 : (fontSize * 0.55).rounded()
                result.append(NSAttributedString(
                    string: "────────",
                    attributes: [
                        .font: bodyFont,
                        .foregroundColor: mutedColor
                    ]
                ))
            }

            if prompt {
                style.paragraphSpacingBefore = afterGap ? 8 : 0
                style.paragraphSpacing = 0
            }
            if result.length > blockStart {
                applyStyle(style, to: result, from: blockStart, font: bodyFont)
                if afterGap {
                    // Spacing before applies per newline in TextKit. The 8pt
                    // gap belongs only to the first line after a blank line.
                    let string = result.string as NSString
                    let line = string.paragraphRange(for: NSRange(location: blockStart, length: 0))
                    let end = NSMaxRange(line)
                    if end < result.length {
                        let continued = style.mutableCopy() as! NSMutableParagraphStyle
                        continued.paragraphSpacingBefore = 0
                        result.addAttribute(.paragraphStyle, value: continued, range: NSRange(location: end, length: result.length - end))
                    }
                }
            }
        }

        if !highlightQuery.isEmpty {
            applyHighlight(highlightQuery, to: result, color: highlightBg)
        }
        return result
    }

    // TextKit 1 puts minimumLineHeight's extra leading above the glyphs.
    // Split it evenly, keeping line advances and NSTextTable geometry intact.
    private static func applyStyle(_ style: NSParagraphStyle, to text: NSMutableAttributedString, from start: Int, font: NSFont) {
        let naturalHeight = floor(font.ascender - font.descender)
        let lift = max(0, (style.minimumLineHeight - naturalHeight) / 2)
        text.addAttributes([.paragraphStyle: style, .baselineOffset: lift],
                           range: NSRange(location: start, length: text.length - start))
    }

    /// A table TextKit lays out itself: columns share the panel's width by their content, and cells wrap.
    private static func appendTable(
        _ table: FeedMarkdown.Table, to out: NSMutableAttributedString, endsText: Bool,
        bodyFont: NSFont, headingFont: NSFont, codeFont: NSFont, lineHeight: CGFloat,
        textColor: NSColor, linkColor: NSColor, codeColor: NSColor, border: NSColor, headerBg: NSColor
    ) {
        let grid = NSTextTable()
        grid.numberOfColumns = table.alignments.count
        grid.layoutAlgorithm = .automaticLayoutAlgorithm
        grid.collapsesBorders = true
        grid.hidesEmptyCells = false
        let texts = ([table.header] + table.rows).enumerated().map { y, cells in
            cells.map { cell in
                let text = NSMutableAttributedString()
                appendInlines(cell, to: text, baseFont: y == 0 ? headingFont : bodyFont, codeFont: codeFont, textColor: textColor, linkColor: linkColor, codeColor: codeColor)
                return text
            }
        }
        let widths = columnShares(texts, columns: table.alignments.count, room: bodyFont.pointSize * 27)
        for (y, cells) in texts.enumerated() {
            for (x, cell) in cells.enumerated() {
                let block = NSTextTableBlock(table: grid, startingRow: y, rowSpan: 1, startingColumn: x, columnSpan: 1)
                block.setContentWidth(widths[x] * 100, type: .percentageValueType)
                block.setBorderColor(border)
                block.setWidth(1, type: .absoluteValueType, for: .border)
                block.setWidth(6, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(6, type: .absoluteValueType, for: .padding, edge: .maxX)
                block.setWidth(3, type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(3, type: .absoluteValueType, for: .padding, edge: .maxY)
                if y == 0 { block.backgroundColor = headerBg }
                let style = NSMutableParagraphStyle()
                style.minimumLineHeight = lineHeight
                style.textBlocks = [block]
                style.alignment = switch table.alignments[x] { case .leading: .left; case .center: .center; case .trailing: .right }
                let start = out.length
                out.append(cell)
                // A cell is a paragraph. One that ends the text has no line break, which would show as an empty line.
                let last = endsText && y == table.rows.count && x == cells.count - 1
                if !last || out.length == start { out.append(NSAttributedString(string: last ? "\u{200B}" : "\n", attributes: [.font: bodyFont])) }
                applyStyle(style, to: out, from: start, font: bodyFont)
            }
        }
    }

    /// Each column's part of the width, as browsers share it: what its longest word needs, then what's left of
    /// `room`, a usual panel's width, by how much more its text would take on one line.
    private static func columnShares(_ rows: [[NSAttributedString]], columns: Int, room: CGFloat) -> [CGFloat] {
        var least = [CGFloat](repeating: 0, count: columns), most = least
        for (x, cell) in rows.flatMap({ $0.enumerated() }) {
            most[x] = max(most[x], cell.size().width)
            let text = cell.string as NSString
            // Chinese and Japanese can break after any character.
            text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: [.byWords, .substringNotRequired]) { _, word, _, _ in
                least[x] = max(least[x], min(cell.attributedSubstring(from: word).size().width + 8, room / 3))
            }
        }
        for x in 0..<columns { least[x] = max(least[x], 12) + 14; most[x] = max(most[x] + 16, least[x]) }
        let least0 = least.reduce(0, +), most0 = most.reduce(0, +)
        let stretch = most0 <= room ? 1 : max(0, room - least0) / max(1, most0 - least0)
        let widths = zip(least, most).map { $0 + ($1 - $0) * stretch }, all = widths.reduce(0, +)
        return widths.map { $0 / all }
    }

    private static func appendInlines(
        _ inlines: [FeedMarkdown.Inline],
        to out: NSMutableAttributedString,
        baseFont: NSFont,
        codeFont: NSFont,
        textColor: NSColor,
        linkColor: NSColor,
        codeColor: NSColor,
        strongColor: NSColor? = nil,
        tagColor: NSColor? = nil,
        isBold: Bool = false,
        isItalic: Bool = false,
        isStrikethrough: Bool = false,
        linkURL: URL? = nil
    ) {
        let resolvedFont = styledFont(base: baseFont, bold: isBold, italic: isItalic)
        for inline in inlines {
            switch inline {
            case .promptTag(let line):
                out.append(NSAttributedString(string: line, attributes: [.font: baseFont, .foregroundColor: tagColor ?? textColor]))
            case .text(let s):
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: resolvedFont,
                    .foregroundColor: linkURL != nil ? linkColor : textColor
                ]
                if isStrikethrough {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
                if let linkURL {
                    attrs[.link] = linkURL
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                out.append(NSAttributedString(string: s, attributes: attrs))

            case .code(let code):
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: codeFont,
                    .foregroundColor: linkURL != nil ? linkColor : codeColor
                ]
                if let linkURL {
                    attrs[.link] = linkURL
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                out.append(NSAttributedString(string: code, attributes: attrs))

            case .strong(let children):
                appendInlines(
                    children, to: out, baseFont: baseFont, codeFont: codeFont,
                    textColor: strongColor ?? textColor, linkColor: linkColor, codeColor: codeColor,
                    isBold: true, isItalic: isItalic, isStrikethrough: isStrikethrough, linkURL: linkURL
                )

            case .emphasis(let children):
                appendInlines(
                    children, to: out, baseFont: baseFont, codeFont: codeFont,
                    textColor: textColor, linkColor: linkColor, codeColor: codeColor, strongColor: strongColor,
                    isBold: isBold, isItalic: true, isStrikethrough: isStrikethrough, linkURL: linkURL
                )

            case .strikethrough(let children):
                appendInlines(
                    children, to: out, baseFont: baseFont, codeFont: codeFont,
                    textColor: textColor, linkColor: linkColor, codeColor: codeColor, strongColor: strongColor,
                    isBold: isBold, isItalic: isItalic, isStrikethrough: true, linkURL: linkURL
                )

            case .link(let label, let destination):
                let url = URL(string: destination)
                    ?? URL(string: destination.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "")
                appendInlines(
                    label, to: out, baseFont: baseFont, codeFont: codeFont,
                    textColor: textColor, linkColor: linkColor, codeColor: codeColor, strongColor: strongColor,
                    isBold: isBold, isItalic: isItalic, isStrikethrough: isStrikethrough, linkURL: url
                )
            }
        }
    }

    private static func styledFont(base: NSFont, bold: Bool, italic: Bool) -> NSFont {
        var font = base
        if bold {
            font = NSFont.systemFont(ofSize: base.pointSize, weight: .semibold)
        }
        if italic {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        return font
    }

    static func applyHighlight(_ query: String, to attributed: NSMutableAttributedString, color: NSColor) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let full = attributed.string as NSString
        var searchRange = NSRange(location: 0, length: full.length)
        while searchRange.length > 0 {
            let found = full.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange)
            guard found.location != NSNotFound else { break }
            attributed.addAttribute(.backgroundColor, value: color, range: found)
            let next = found.location + max(1, found.length)
            searchRange = NSRange(location: next, length: full.length - next)
        }
    }
}

// MARK: - Search Highlighted SwiftUI Text Helper

enum FeedHighlightText {
    static func text(
        _ source: String,
        query: String,
        highlightColor: Color
    ) -> Text {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return Text(verbatim: source) }
        return Text(attributed(source, query: q, highlightColor: highlightColor))
    }

    static func attributed(
        _ source: String,
        query: String,
        highlightColor: Color
    ) -> AttributedString {
        var attr = AttributedString(source)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return attr }
        var start = attr.startIndex
        while start < attr.endIndex,
              let range = attr[start...].range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) {
            attr[range].backgroundColor = highlightColor
            start = range.upperBound
        }
        return attr
    }
}

// MARK: - TextKit 1 Prose View

// TextKit 1 gives fillBackgroundRectArray the actual per-line rectangles,
// including wrapped selections, bidirectional runs and cells. Leave text
// blocks (their borders and header fills) and paragraph layout to AppKit.
final class FeedProseLayoutManager: NSLayoutManager {
    override func fillBackgroundRectArray(
        _ rectArray: UnsafePointer<NSRect>, count: Int, forCharacterRange range: NSRange, color: NSColor
    ) {
        guard let storage = textStorage, range.location < storage.length,
              let style = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle,
              style.minimumLineHeight > 0 else {
            return super.fillBackgroundRectArray(rectArray, count: count, forCharacterRange: range, color: color)
        }
        let height = style.minimumLineHeight
        // Keep about 1.25 em of the 1.55 em prose / 1.4 em cell line.
        let inset = (height * (style.textBlocks.isEmpty ? 0.10 : 0.05) * 2).rounded() / 2
        for rect in UnsafeBufferPointer(start: rectArray, count: count) {
            guard rect.height == height, rect.width > 1 else {
                rect.fill()
                continue
            }
            rect.insetBy(dx: 0, dy: inset).fill()
        }
    }
}

/// Non-scrolling TextKit 1 `NSTextView` sized to its exact wrapped content height.
/// Provides smooth text selection within each assistant message, clickable links,
/// and zero scroll-wheel interception.
struct FeedProseTextView: NSViewRepresentable {
    let attributedText: NSAttributedString
    let contentIdentity: Int
    let linkColor: NSColor
    let selectionColor: NSColor
    let remote: Bool
    let onOpenLink: (URL) -> Void
    var rawPrompt: String?
    var limitLines = false

    func makeCoordinator() -> Coordinator {
        Coordinator(onOpenLink: onOpenLink)
    }

    @MainActor private static var textViewPool: [SizedProseTextView] = []
    private static let maxPoolSize = 24

    func makeNSView(context: Context) -> SizedProseTextView {
        let view: SizedProseTextView
        if let recycled = Self.textViewPool.popLast() {
            view = recycled
        } else {
            view = SizedProseTextView(usingTextLayoutManager: false)
            view.textContainer?.replaceLayoutManager(FeedProseLayoutManager())
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.textContainerInset = .zero
            view.textContainer?.lineFragmentPadding = 0
            view.textContainer?.widthTracksTextView = false
            view.textContainer?.heightTracksTextView = false
            view.isHorizontallyResizable = false
            view.isVerticallyResizable = false
            view.isAutomaticLinkDetectionEnabled = false
            view.isAutomaticDataDetectionEnabled = false
            view.isContinuousSpellCheckingEnabled = false
            view.isGrammarCheckingEnabled = false
            view.isAutomaticSpellingCorrectionEnabled = false
            view.isAutomaticQuoteSubstitutionEnabled = false
            view.isAutomaticDashSubstitutionEnabled = false
            view.isAutomaticTextReplacementEnabled = false
            view.isAutomaticTextCompletionEnabled = false
            view.allowsUndo = false
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            view.setContentHuggingPriority(.required, for: .vertical)
        }
        view.delegate = context.coordinator
        // A pooled view still has its previous frame and backing layer here.
        // SwiftUI mounts it at the new host's bounds before updateNSView.
        // Install the text there so TextKit never sees it in the old frame.
        return view
    }

    static func dismantleNSView(_ nsView: SizedProseTextView, coordinator: Coordinator) {
        nsView.delegate = nil
        if nsView.selectedRange().length > 0 {
            nsView.setSelectedRange(NSRange(location: 0, length: 0))
        }
        nsView.rawPrompt = nil
        nsView.appliedIdentity = 0
        nsView.cachedMeasurement = nil
        nsView.proposedMeasurement = nil
        if textViewPool.count < maxPoolSize {
            textViewPool.append(nsView)
        }
    }

    func updateNSView(_ view: SizedProseTextView, context: Context) {
        context.coordinator.onOpenLink = onOpenLink
        view.remote = remote
        view.rawPrompt = rawPrompt
        view.lineLimit = limitLines ? 8 : 0
        if view.appliedIdentity != contentIdentity || view.textStorage?.length != attributedText.length {
            view.linkTextAttributes = [
                .foregroundColor: linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .cursor: NSCursor.pointingHand
            ]
            view.selectedTextAttributes = [
                .backgroundColor: selectionColor
            ]
            view.appliedIdentity = contentIdentity
            view.cachedMeasurement = nil
            view.proposedMeasurement = nil
            view.textStorage?.setAttributedString(attributedText)
            view.invalidateIntrinsicContentSize()
            view.needsDisplay = true
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SizedProseTextView, context: Context) -> CGSize? {
        let width: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 1 {
            width = proposedWidth
        } else if nsView.bounds.width > 1 {
            width = nsView.bounds.width
        } else {
            return nil
        }
        return nsView.measuredSize(forWidth: width)
    }

    final class SizedProseTextView: NSTextView {
        var lineLimit = 0 {
            didSet {
                guard oldValue != lineLimit else { return }
                cachedMeasurement = nil
                proposedMeasurement = nil
                textContainer?.maximumNumberOfLines = lineLimit
                textContainer?.lineBreakMode = .byClipping
            }
        }
        var appliedIdentity: Int = 0
        var cachedMeasurement: (width: CGFloat, height: CGFloat)?
        var proposedMeasurement: (width: CGFloat, height: CGFloat)?

        // SwiftUI can probe another width after committing a frame, without
        // ever setting the frame again. Keep those probes off the layout
        // manager used for painting, selection and hit testing.
        private lazy var probe: NSTextContainer = {
            let layout = NSLayoutManager()
            layout.backgroundLayoutEnabled = false
            let container = NSTextContainer()
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            textStorage?.addLayoutManager(layout)
            return container
        }()

        override var intrinsicContentSize: NSSize {
            let height = bounds.width > 1 ? measuredSize(forWidth: bounds.width).height
                : cachedMeasurement?.height ?? NSView.noIntrinsicMetric
            return NSSize(width: NSView.noIntrinsicMetric, height: height)
        }

        func measuredSize(forWidth width: CGFloat) -> CGSize {
            let proposed = floor(width)
            let speculative = bounds.width > 1 && proposed != floor(bounds.width)
            if let cached = speculative ? proposedMeasurement : cachedMeasurement, cached.width == proposed {
                return CGSize(width: width, height: cached.height)
            }
            guard let container = speculative ? probe : textContainer, let layout = container.layoutManager else {
                return CGSize(width: width, height: 18)
            }
            container.maximumNumberOfLines = lineLimit
            container.lineBreakMode = .byClipping
            container.widthTracksTextView = false
            container.heightTracksTextView = false
            container.size = NSSize(width: proposed, height: .greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            let height = max(1, ceil(layout.usedRect(for: container).maxY))
            if speculative { proposedMeasurement = (proposed, height) }
            else { cachedMeasurement = (proposed, height) }
            return CGSize(width: width, height: height)
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            let width = floor(bounds.width)
            guard width > 1, let container = textContainer, container.size.width != width else { return }
            container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
            cachedMeasurement = nil
            invalidateIntrinsicContentSize()
        }

        var remote = false
        var rawPrompt: String?
        @objc private func copyPrompt() {
            guard let rawPrompt else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(rawPrompt, forType: .string)
        }
        override func menu(for event: NSEvent) -> NSMenu? {
            let result = super.menu(for: event) ?? NSMenu()
            if rawPrompt != nil {
                let item = NSMenuItem(title: "Copy prompt", action: #selector(copyPrompt), keyEquivalent: "")
                item.target = self
                result.insertItem(item, at: 0)
            }
            if let file = revealTarget(at: convert(event.locationInWindow, from: nil)) {
                FinderReveal.add(to: result, url: file)
            }
            return result
        }

        func revealTarget(at point: NSPoint) -> URL? {
            guard let layout = layoutManager, let container = textContainer else { return nil }
            let location = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            let glyph = layout.glyphIndex(for: location, in: container)
            guard glyph < layout.numberOfGlyphs,
                  layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(location),
                  let url = textStorage?.attribute(.link, at: layout.characterIndexForGlyph(at: glyph), effectiveRange: nil) as? URL else { return nil }
            return FinderReveal.link(url, remote: remote, vaults: RemoteHosts.shared.obsidianVaults)
        }

        // Never capture scroll wheel events; let the enclosing feed NSScrollView scroll smoothly.
        override func scrollWheel(with event: NSEvent) {
            nextResponder?.scrollWheel(with: event)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onOpenLink: (URL) -> Void

        init(onOpenLink: @escaping (URL) -> Void) {
            self.onOpenLink = onOpenLink
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = link as? URL {
                onOpenLink(url)
                return true
            }
            if let str = link as? String, let url = URL(string: str) {
                onOpenLink(url)
                return true
            }
            return false
        }
    }
}

// MARK: - Complete Assistant Markdown View

struct AgentFeedMarkdownView: View, Equatable {
    let text: String
    let parsed: [FeedMarkdown.Segment]
    var mode: FeedMarkdownCache.Mode = .assistant
    var rawPrompt: String?
    var limitLines = false
    @Environment(\.agentStrongInk) private var strongInk
    let fontSize: CGFloat
    let theme: WorkspaceTheme
    let highlightQuery: String
    let remote: Bool
    let onOpenLink: (URL) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.remote == rhs.remote && lhs.text == rhs.text && lhs.mode == rhs.mode
            && lhs.rawPrompt == rhs.rawPrompt && lhs.limitLines == rhs.limitLines
            && lhs.fontSize == rhs.fontSize
            && lhs.theme == rhs.theme
            && lhs.highlightQuery == rhs.highlightQuery
    }

    private func proseWidth(_ index: Int) -> CGFloat {
        if case .prose(let blocks) = parsed[index],
           blocks.contains(where: { if case .table = $0 { return true }; return false }) { return .infinity }
        return 50 * fontSize
    }

    private var codeBackgroundColor: Color {
        theme.code.lowercased() == theme.background.lowercased()
            ? theme.surfaceColor
            : Color(nsColor: NSColor(themeHex: theme.code))
    }

    var body: some View {
        let (baseIdentity, segments) = FeedMarkdownCache.shared.render(
            for: text,
            parsed: parsed,
            mode: mode,
            strongInk: strongInk,
            fontSize: fontSize,
            theme: theme,
            highlightQuery: highlightQuery
        )
        let linkNS = NSColor(themeHex: theme.color(.link))
        let selNS = NSColor(themeHex: theme.color(.selection))

        if segments.count == 1, case .prose(let attr) = segments[0] {
            FeedProseTextView(
                attributedText: attr,
                contentIdentity: baseIdentity,
                linkColor: linkNS,
                selectionColor: selNS, remote: remote,
                onOpenLink: onOpenLink, rawPrompt: rawPrompt, limitLines: limitLines
            )
            .frame(maxWidth: proseWidth(0), alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(segments.enumerated()), id: \.offset) { idx, segment in
                    switch segment {
                    case .prose(let attr):
                        FeedProseTextView(
                            attributedText: attr,
                            contentIdentity: baseIdentity ^ (idx &* 31),
                            linkColor: linkNS,
                            selectionColor: selNS, remote: remote,
                            onOpenLink: onOpenLink, rawPrompt: rawPrompt, limitLines: limitLines
                        )
                        .frame(maxWidth: proseWidth(idx), alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)

                    case .codeBlock(_, let code):
                        ScrollView(.horizontal, showsIndicators: true) {
                            FeedHighlightText.text(
                                code,
                                query: highlightQuery,
                                highlightColor: theme.attentionColor.opacity(0.38)
                            )
                            .font(.system(size: max(10, fontSize - 1.5), design: .monospaced))
                            .lineSpacing(max(2, fontSize * 0.25))
                            .foregroundStyle(theme.textColor)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(codeBackgroundColor, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(theme.borderColor, lineWidth: 1)
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
