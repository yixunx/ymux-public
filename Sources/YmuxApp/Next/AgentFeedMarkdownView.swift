import AppKit
import SwiftUI
import YmuxCore

// MARK: - Markdown AttributedString Builder & Cache

@MainActor final class FeedMarkdownCache {
    static let shared = FeedMarkdownCache()

    struct Key: Hashable {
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

    func segments(
        for text: String,
        parsed: [FeedMarkdown.Segment]? = nil,
        fontSize: CGFloat,
        theme: WorkspaceTheme,
        highlightQuery: String
    ) -> [RenderedSegment] {
        let q = highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let themeKey = [
            theme.id, theme.background, theme.surface, theme.code,
            theme.color(.text), theme.color(.secondaryText),
            theme.color(.mutedText), theme.color(.link), theme.color(.attention)
        ].joined(separator: "|")
        let key = Key(
            text: text,
            fontSize: Int((fontSize * 10).rounded()),
            themeKey: themeKey,
            highlight: q.lowercased()
        )
        if let hit = entries[key] {
            return hit
        }
        let parsed = parsed ?? FeedMarkdown.parse(text)
        let rendered: [RenderedSegment] = parsed.map { seg in
            switch seg {
            case .prose(let blocks):
                return .prose(Self.buildAttributedString(
                    blocks: blocks,
                    fontSize: fontSize,
                    theme: theme,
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
        return rendered
    }

    static func buildAttributedString(
        blocks: [FeedMarkdown.Block],
        fontSize: CGFloat,
        theme: WorkspaceTheme,
        highlightQuery: String
    ) -> NSAttributedString {
        let textColor = NSColor(themeHex: theme.color(.text))
        let secondaryColor = NSColor(themeHex: theme.color(.secondaryText))
        let mutedColor = NSColor(themeHex: theme.color(.mutedText))
        let linkColor = NSColor(themeHex: theme.color(.link))
        let inlineCodeBg = NSColor(themeHex: theme.surface)
        let highlightBg = NSColor(themeHex: theme.color(.attention)).withAlphaComponent(0.38)

        let bodyFont = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        let headingFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let inlineCodeFont = NSFont.monospacedSystemFont(ofSize: max(10, (fontSize * 0.89).rounded()), weight: .regular)
        let lineHeight = (fontSize * 1.55).rounded()
        let indentStep = (fontSize * 1.35).rounded()

        let result = NSMutableAttributedString()

        for (index, block) in blocks.enumerated() {
            let isFirst = index == 0
            let isLast = index == blocks.count - 1
            let nextIsList: Bool = {
                guard index + 1 < blocks.count else { return false }
                if case .listItem = blocks[index + 1] { return true }
                return false
            }()

            if index > 0, case .table = blocks[index - 1] {
                // Its last cell ended the line; this is only the space below it.
                let gap = NSMutableParagraphStyle()
                gap.maximumLineHeight = (fontSize * 0.6).rounded()
                result.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 4), .paragraphStyle: gap]))
            } else if !isFirst {
                result.append(NSAttributedString(string: "\n"))
            }

            let blockStart = result.length
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = lineHeight
            style.lineBreakMode = .byWordWrapping

            switch block {
            case .paragraph(let inlines):
                style.paragraphSpacing = isLast ? 0 : (fontSize * 0.55).rounded()
                appendInlines(
                    inlines,
                    to: result,
                    baseFont: bodyFont,
                    codeFont: inlineCodeFont,
                    textColor: textColor,
                    linkColor: linkColor,
                    inlineCodeBg: inlineCodeBg
                )

            case .heading(_, let inlines):
                style.paragraphSpacingBefore = isFirst ? 0 : (fontSize * 0.85).rounded()
                style.paragraphSpacing = isLast ? 0 : (fontSize * 0.30).rounded()
                appendInlines(
                    inlines,
                    to: result,
                    baseFont: headingFont,
                    codeFont: NSFont.monospacedSystemFont(ofSize: inlineCodeFont.pointSize, weight: .semibold),
                    textColor: textColor,
                    linkColor: linkColor,
                    inlineCodeBg: inlineCodeBg
                )

            case .listItem(let ordered, let ordinal, let depth, let inlines):
                let baseIndent = CGFloat(depth) * indentStep
                let markerWidth = ordered ? max(indentStep, (fontSize * 1.6).rounded()) : indentStep
                style.firstLineHeadIndent = baseIndent
                style.headIndent = baseIndent + markerWidth
                style.tabStops = [NSTextTab(textAlignment: .left, location: baseIndent + markerWidth)]
                style.paragraphSpacing = isLast ? 0 : (nextIsList ? (fontSize * 0.22).rounded() : (fontSize * 0.55).rounded())

                let marker = ordered ? "\(ordinal).\t" : "•\t"
                result.append(NSAttributedString(
                    string: marker,
                    attributes: [
                        .font: bodyFont,
                        .foregroundColor: mutedColor
                    ]
                ))
                appendInlines(
                    inlines,
                    to: result,
                    baseFont: bodyFont,
                    codeFont: inlineCodeFont,
                    textColor: textColor,
                    linkColor: linkColor,
                    inlineCodeBg: inlineCodeBg
                )

            case .blockquote(let inlines):
                style.firstLineHeadIndent = 10
                style.headIndent = 14
                style.paragraphSpacing = isLast ? 0 : (fontSize * 0.55).rounded()
                result.append(NSAttributedString(
                    string: "▍ ",
                    attributes: [
                        .font: bodyFont,
                        .foregroundColor: mutedColor
                    ]
                ))
                appendInlines(
                    inlines,
                    to: result,
                    baseFont: bodyFont,
                    codeFont: inlineCodeFont,
                    textColor: secondaryColor,
                    linkColor: linkColor,
                    inlineCodeBg: inlineCodeBg
                )

            case .table(let table):
                // Cells bring their own paragraph styles.
                appendTable(table, to: result, endsText: isLast, bodyFont: bodyFont, headingFont: headingFont, codeFont: inlineCodeFont, lineHeight: (fontSize * 1.4).rounded(),
                            textColor: textColor, linkColor: linkColor, inlineCodeBg: inlineCodeBg, border: mutedColor.withAlphaComponent(0.35), headerBg: inlineCodeBg)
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

            let blockLen = result.length - blockStart
            if blockLen > 0 {
                result.addAttribute(.paragraphStyle, value: style, range: NSRange(location: blockStart, length: blockLen))
            }
        }

        if !highlightQuery.isEmpty {
            applyHighlight(highlightQuery, to: result, color: highlightBg)
        }
        return result
    }

    /// A table TextKit lays out itself: columns share the panel's width by their content, and cells wrap.
    private static func appendTable(
        _ table: FeedMarkdown.Table, to out: NSMutableAttributedString, endsText: Bool,
        bodyFont: NSFont, headingFont: NSFont, codeFont: NSFont, lineHeight: CGFloat,
        textColor: NSColor, linkColor: NSColor, inlineCodeBg: NSColor, border: NSColor, headerBg: NSColor
    ) {
        let grid = NSTextTable()
        grid.numberOfColumns = table.alignments.count
        grid.layoutAlgorithm = .automaticLayoutAlgorithm
        grid.collapsesBorders = true
        grid.hidesEmptyCells = false
        let texts = ([table.header] + table.rows).enumerated().map { y, cells in
            cells.map { cell in
                let text = NSMutableAttributedString()
                appendInlines(cell, to: text, baseFont: y == 0 ? headingFont : bodyFont, codeFont: codeFont, textColor: textColor, linkColor: linkColor, inlineCodeBg: y == 0 ? .clear : inlineCodeBg)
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
                out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: start, length: out.length - start))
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
        inlineCodeBg: NSColor,
        isBold: Bool = false,
        isItalic: Bool = false,
        isStrikethrough: Bool = false,
        linkURL: URL? = nil
    ) {
        let resolvedFont = styledFont(base: baseFont, bold: isBold, italic: isItalic)
        for inline in inlines {
            switch inline {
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
                }
                out.append(NSAttributedString(string: s, attributes: attrs))

            case .code(let code):
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: codeFont,
                    .foregroundColor: linkURL != nil ? linkColor : textColor,
                    .backgroundColor: inlineCodeBg
                ]
                if let linkURL {
                    attrs[.link] = linkURL
                }
                out.append(NSAttributedString(string: " \(code) ", attributes: attrs))

            case .strong(let children):
                appendInlines(
                    children, to: out, baseFont: baseFont, codeFont: codeFont,
                    textColor: textColor, linkColor: linkColor, inlineCodeBg: inlineCodeBg,
                    isBold: true, isItalic: isItalic, isStrikethrough: isStrikethrough, linkURL: linkURL
                )

            case .emphasis(let children):
                appendInlines(
                    children, to: out, baseFont: baseFont, codeFont: codeFont,
                    textColor: textColor, linkColor: linkColor, inlineCodeBg: inlineCodeBg,
                    isBold: isBold, isItalic: true, isStrikethrough: isStrikethrough, linkURL: linkURL
                )

            case .strikethrough(let children):
                appendInlines(
                    children, to: out, baseFont: baseFont, codeFont: codeFont,
                    textColor: textColor, linkColor: linkColor, inlineCodeBg: inlineCodeBg,
                    isBold: isBold, isItalic: isItalic, isStrikethrough: true, linkURL: linkURL
                )

            case .link(let label, let destination):
                let url = URL(string: destination)
                    ?? URL(string: destination.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "")
                appendInlines(
                    label, to: out, baseFont: baseFont, codeFont: codeFont,
                    textColor: textColor, linkColor: linkColor, inlineCodeBg: inlineCodeBg,
                    isBold: isBold, isItalic: isItalic, isStrikethrough: isStrikethrough, linkURL: url
                )
            }
        }
    }

    private static func styledFont(base: NSFont, bold: Bool, italic: Bool) -> NSFont {
        var font = base
        if bold {
            font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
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
        view.remote = remote
        applyContent(to: view)
        return view
    }

    static func dismantleNSView(_ nsView: SizedProseTextView, coordinator: Coordinator) {
        nsView.delegate = nil
        if nsView.selectedRange().length > 0 {
            nsView.setSelectedRange(NSRange(location: 0, length: 0))
        }
        nsView.appliedIdentity = 0
        nsView.cachedMeasurement = nil
        nsView.lastLaidOutWidth = 0
        if textViewPool.count < maxPoolSize {
            textViewPool.append(nsView)
        }
    }

    func updateNSView(_ nsView: SizedProseTextView, context: Context) {
        context.coordinator.onOpenLink = onOpenLink
        nsView.remote = remote
        applyContent(to: nsView)
    }

    private func applyContent(to view: SizedProseTextView) {
        if view.appliedIdentity != contentIdentity || view.textStorage?.length != attributedText.length {
            view.linkTextAttributes = [
                .foregroundColor: linkColor,
                .cursor: NSCursor.pointingHand
            ]
            view.selectedTextAttributes = [
                .backgroundColor: selectionColor
            ]
            view.appliedIdentity = contentIdentity
            view.cachedMeasurement = nil
            view.textStorage?.setAttributedString(attributedText)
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
        var appliedIdentity: Int = 0
        var cachedMeasurement: (width: CGFloat, height: CGFloat)?
        var lastLaidOutWidth: CGFloat = 0

        override var intrinsicContentSize: NSSize {
            if let cached = cachedMeasurement {
                return NSSize(width: NSView.noIntrinsicMetric, height: cached.height)
            }
            if bounds.width > 1 {
                let size = measuredSize(forWidth: bounds.width)
                return NSSize(width: NSView.noIntrinsicMetric, height: size.height)
            }
            return NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }

        func measuredSize(forWidth width: CGFloat) -> CGSize {
            let quantizedWidth = floor(width)
            if let cached = cachedMeasurement, abs(cached.width - quantizedWidth) < 0.5 {
                return CGSize(width: width, height: cached.height)
            }
            guard let container = textContainer, let layoutManager else {
                return CGSize(width: width, height: 18)
            }
            container.widthTracksTextView = false
            container.heightTracksTextView = false
            container.size = NSSize(width: quantizedWidth, height: .greatestFiniteMagnitude)
            layoutManager.ensureLayout(for: container)
            let rect = layoutManager.usedRect(for: container)
            let height = max(1, ceil(rect.height))
            cachedMeasurement = (quantizedWidth, height)
            return CGSize(width: width, height: height)
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            let quantized = floor(newSize.width)
            if quantized > 1, abs(quantized - lastLaidOutWidth) >= 0.5 {
                lastLaidOutWidth = quantized
                cachedMeasurement = nil
                if let container = textContainer {
                    container.size = NSSize(width: quantized, height: .greatestFiniteMagnitude)
                }
                invalidateIntrinsicContentSize()
            }
        }

        var remote = false
        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = super.menu(for: event)
            guard let file = revealTarget(at: convert(event.locationInWindow, from: nil)) else { return menu }
            let result = menu ?? NSMenu()
            FinderReveal.add(to: result, url: file)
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
    let parsed: [FeedMarkdown.Segment]?
    let fontSize: CGFloat
    let theme: WorkspaceTheme
    let highlightQuery: String
    let remote: Bool
    let onOpenLink: (URL) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.remote == rhs.remote && lhs.text == rhs.text
            && lhs.fontSize == rhs.fontSize
            && lhs.theme == rhs.theme
            && lhs.highlightQuery == rhs.highlightQuery
    }

    private var codeBackgroundColor: Color {
        theme.code.lowercased() == theme.background.lowercased()
            ? theme.surfaceColor
            : Color(nsColor: NSColor(themeHex: theme.code))
    }

    private var contentIdentity: Int {
        var hasher = Hasher()
        hasher.combine(text)
        hasher.combine(Int((fontSize * 10).rounded()))
        hasher.combine(theme.id)
        hasher.combine(theme.background)
        let textHex: String = theme.color(.text)
        let linkHex: String = theme.color(.link)
        hasher.combine(textHex)
        hasher.combine(linkHex)
        hasher.combine(highlightQuery.lowercased())
        return hasher.finalize()
    }

    var body: some View {
        let segments = FeedMarkdownCache.shared.segments(
            for: text,
            parsed: parsed,
            fontSize: fontSize,
            theme: theme,
            highlightQuery: highlightQuery
        )
        let linkNS = NSColor(themeHex: theme.color(.link))
        let selNS = NSColor(themeHex: theme.color(.selection))
        let baseIdentity = contentIdentity

        if segments.count == 1, case .prose(let attr) = segments[0] {
            FeedProseTextView(
                attributedText: attr,
                contentIdentity: baseIdentity,
                linkColor: linkNS,
                selectionColor: selNS, remote: remote,
                onOpenLink: onOpenLink
            )
            .frame(maxWidth: .infinity, alignment: .leading)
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
                            onOpenLink: onOpenLink
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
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
