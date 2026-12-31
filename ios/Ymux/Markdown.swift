import Foundation
import SwiftUI
import UIKit
import YmuxProtocol

/// Discussion Markdown for `Text`. Foundation parses the full syntax, but `Text`
/// shows only inline styles and drops block structure, so paragraphs and list
/// items would run together. This keeps each block on its own line, marks list
/// items and quotes, and sizes headings. Links stay tappable. Text that can't be
/// parsed shows as written. Tables can't be a `Text`: `segments` splits them out
/// for `MarkdownView` to draw as grids, and `attributed` puts each row on a line.
enum MarkdownText {
    static func attributed(_ source: String) -> AttributedString {
        guard let parsed = parse(source) else { return AttributedString(source) }
        return blocks(parsed)
    }

    /// A post's text and tables, in order.
    static func segments(_ source: String) -> [MarkdownSegment] {
        guard let parsed = parse(source) else { return [.text(AttributedString(source))] }
        var out: [MarkdownSegment] = []
        var start: AttributedString.Index?, table: Int?
        func flush(upTo end: AttributedString.Index) {
            guard let from = start, from < end else { return }
            let part = AttributedString(parsed[from..<end])
            if table != nil { out.append(.table(MarkdownTable(part))) } else if !part.characters.isEmpty { out.append(.text(blocks(part))) }
        }
        for run in parsed.runs {
            let id = run.presentationIntent?.components.first { if case .table = $0.kind { true } else { false } }?.identity
            if start == nil { start = run.range.lowerBound; table = id }
            else if id != table { flush(upTo: run.range.lowerBound); start = run.range.lowerBound; table = id }
        }
        flush(upTo: parsed.endIndex)
        return out
    }

    private static func parse(_ source: String) -> AttributedString? {
        let options = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? MarkdownEmphasis.parse(source, options: options)).map { GoalMentionMarks.mark($0, source: source) }
    }

    /// A run with its block structure removed, keeping inline styles and links.
    fileprivate static func inline(_ parsed: AttributedString, _ run: AttributedString.Runs.Run) -> AttributedString {
        var piece = AttributedString(parsed[run.range].characters)
        piece.mergeAttributes(run.attributes, mergePolicy: .keepNew)
        piece.presentationIntent = nil
        return piece
    }

    private static func blocks(_ parsed: AttributedString) -> AttributedString {
        var out = AttributedString()
        var lastBlock: Int?
        var lastList: Int?
        var lastRow: Int?
        for run in parsed.runs {
            let intent = run.presentationIntent
            let block = intent?.components.first?.identity
            var piece = inline(parsed, run)
            let kinds = intent?.components.map(\.kind) ?? []
            // The outermost list the block is in: items of one list (nested ones too) take one line each.
            let list = intent?.components.last { if case .orderedList = $0.kind { true } else if case .unorderedList = $0.kind { true } else { false } }?.identity
            // A table row's cells share a line (MarkdownView draws tables as grids; this is for one-line places).
            let row = intent?.components.first { if case .tableRow = $0.kind { true } else if case .tableHeaderRow = $0.kind { true } else { false } }?.identity
            if block != lastBlock {
                if lastBlock != nil {
                    let sameList = list != nil && list == lastList
                    let sameRow = row != nil && row == lastRow, sameTable = row != nil && lastRow != nil
                    out.append(AttributedString(sameRow ? " · " : sameList || sameTable ? "\n" : "\n\n"))
                }
                var prefix = ""
                let depth = kinds.filter { if case .unorderedList = $0 { true } else if case .orderedList = $0 { true } else { false } }.count
                if depth > 1 { prefix += String(repeating: "    ", count: depth - 1) }
                if let ordinal = kinds.lazy.compactMap({ if case .listItem(let n) = $0 { n } else { nil } }).first {
                    let ordered = kinds.contains { if case .orderedList = $0 { true } else { false } }
                    let innermostList = kinds.first { if case .orderedList = $0 { true } else if case .unorderedList = $0 { true } else { false } }
                    let isOrdered: Bool = { if case .orderedList? = innermostList { true } else { false } }()
                    prefix += ordered && isOrdered ? "\(ordinal). " : "• "
                }
                if kinds.contains(where: { if case .blockQuote = $0 { true } else { false } }) { prefix += "▍ " }
                if !prefix.isEmpty { out.append(AttributedString(prefix)) }
                lastList = list
                lastRow = row
            }
            if let level = kinds.lazy.compactMap({ if case .header(let l) = $0 { l } else { nil } }).first {
                piece.font = level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline
            }
            if kinds.contains(where: { if case .codeBlock = $0 { true } else { false } }) {
                piece.font = .system(.callout, design: .monospaced)
                while piece.characters.last == "\n" { piece.characters.removeLast() }
            }
            out.append(piece)
            lastBlock = block
        }
        return out
    }
}

enum MarkdownSegment: Equatable {
    case text(AttributedString)
    case table(MarkdownTable)
}

/// A Markdown table: the header row, the body rows and each column's alignment.
/// Cells keep their inline styles (bold, code, links).
struct MarkdownTable: Equatable {
    enum Alignment: Equatable { case leading, center, trailing }
    var header: [AttributedString] = []
    var rows: [[AttributedString]] = []
    var alignments: [Alignment] = []
    var columns: Int { max(header.count, rows.map(\.count).max() ?? 0, alignments.count) }

    init(header: [AttributedString], rows: [[AttributedString]], alignments: [Alignment]) {
        self.header = header; self.rows = rows; self.alignments = alignments
    }

    /// From the parsed runs of one table.
    init(_ parsed: AttributedString) {
        var cells: [Int: [Int: AttributedString]] = [:] // row (-1 = header) → column → text
        for run in parsed.runs {
            guard let components = run.presentationIntent?.components else { continue }
            var column: Int?, row: Int?
            for component in components {
                switch component.kind {
                case .tableCell(let n): column = n
                case .tableHeaderRow: row = -1
                case .tableRow(let n): row = n
                case .table(let columns) where alignments.isEmpty:
                    alignments = columns.map { switch $0.alignment { case .center: .center; case .right: .trailing; default: .leading } }
                default: break
                }
            }
            guard let column, let row else { continue }
            cells[row, default: [:]][column, default: AttributedString()].append(MarkdownText.inline(parsed, run))
        }
        let width = max(alignments.count, cells.values.compactMap { $0.keys.max() }.max().map { $0 + 1 } ?? 0)
        func line(_ row: [Int: AttributedString]) -> [AttributedString] { (0..<width).map { row[$0] ?? AttributedString() } }
        header = cells[-1].map(line) ?? []
        rows = cells.keys.filter { $0 >= 0 }.sorted().map { line(cells[$0]!) }
    }
}

/// SwiftUI's selectable Text on iPhone copies the entire block. A read-only
/// UITextView gives a long press word selection and draggable handles (#538).
struct SelectablePostText: UIViewRepresentable {
    let text: AttributedString
    @Environment(AppModel.self) private var model: AppModel?
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize

    final class Coordinator: NSObject, UITextViewDelegate {
        var open: OpenURLAction?
        var parts: [MentionText.Part] = []
        var typeSize: DynamicTypeSize?
        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content else { return defaultAction }
            return UIAction { [weak self] _ in self?.open?(url) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.open = openURL
        let goals = MentionText.mentionsGoals(text) ? model?.goalMentions : nil
        let parts = goals.map { MentionText.parts(text, goals: $0) } ?? [.text(text)]
        // Replacing attributedText on an unrelated update discards an active selection.
        guard coordinator.parts != parts || coordinator.typeSize != typeSize else { return }
        coordinator.parts = parts
        coordinator.typeSize = typeSize
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        view.attributedText = Self.render(parts, traits: traits)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    }

    static func render(_ parts: [MentionText.Part], traits: UITraitCollection) -> NSAttributedString {
        let result = NSMutableAttributedString()
        func append(_ part: AttributedString, color: UIColor = .label) {
            for run in part.runs {
                let intent = run.inlinePresentationIntent ?? []
                let style: UIFont.TextStyle
                switch run.swiftUI.font {
                case .title2.bold(): style = .title2
                case .title3.bold(): style = .title3
                case .headline: style = .headline
                case .system(.callout, design: .monospaced): style = .callout
                default: style = .body
                }
                var font = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
                if style == .callout || intent.contains(.code) {
                    font = .monospacedSystemFont(ofSize: font.pointSize, weight: .regular)
                }
                var symbols = font.fontDescriptor.symbolicTraits
                if style == .title2 || style == .title3 || intent.contains(.stronglyEmphasized) { symbols.insert(.traitBold) }
                if intent.contains(.emphasized) { symbols.insert(.traitItalic) }
                if let descriptor = font.fontDescriptor.withSymbolicTraits(symbols) { font = UIFont(descriptor: descriptor, size: 0) }
                var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                attributes[.link] = run.link
                result.append(NSAttributedString(string: String(part[run.range].characters), attributes: attributes))
            }
        }
        for part in parts {
            switch part {
            case .text(let part): append(part)
            case .goal(let goal, let title):
                if let symbol = goal.status.symbol {
                    let mark = NSTextAttachment()
                    let configuration = UIImage.SymbolConfiguration(textStyle: .caption2)
                    mark.image = UIImage(systemName: symbol, withConfiguration: configuration)?
                        .withTintColor(UIColor(MentionText.color(goal.status)), renderingMode: .alwaysOriginal)
                    result.append(NSAttributedString(attachment: mark))
                    append(AttributedString("\u{00A0}"))
                }
                append(title)
                append(AttributedString(goal.suffix), color: .secondaryLabel)
            }
        }
        return result
    }
}

/// A post's Markdown: selectable text blocks and tables as grids that
/// scroll sideways when they're wider than the screen.
struct MarkdownView: View {
    let segments: [MarkdownSegment]
    let selectRanges: Bool
    init(_ source: String, selectRanges: Bool = false) {
        segments = MarkdownText.segments(source)
        self.selectRanges = selectRanges
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(segments.indices, id: \.self) { index in
                switch segments[index] {
                case .text(let text):
                    if selectRanges {
                        // Keep the same VoiceOver text and individual links as the SwiftUI post.
                        SelectablePostText(text: text)
                            .accessibilityRepresentation { MentionText(text).textSelection(.enabled) }
                    } else { MentionText(text).textSelection(.enabled) }
                case .table(let table): MarkdownTableView(table: table)
                }
            }
        }
    }
}

struct MarkdownTableView: View {
    let table: MarkdownTable
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(AppModel.self) private var model: AppModel?
    /// The table as it reads with the titles of the goals it mentions (#478), for its columns' widths.
    private var measured: MarkdownTable {
        guard (table.header + table.rows.joined()).contains(where: MentionText.mentionsGoals) else { return table }
        let goals = model?.goalMentions
        func shown(_ cells: [AttributedString]) -> [AttributedString] { cells.map { MentionText.plain($0, goals: goals, marks: true) } }
        return MarkdownTable(header: shown(table.header), rows: table.rows.map(shown), alignments: table.alignments)
    }
    var body: some View {
        // Each column gets a definite width, so a cell's text wraps where it's measured and drawn.
        // (Unsized text in a sideways scroll view drew wrapped lines over the next row.)
        let widths = MarkdownTableLayout.columnWidths(measured)
        ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                if !table.header.isEmpty {
                    GridRow { ForEach(0..<table.columns, id: \.self) { cell(table.header[safe: $0], column: $0, width: widths[$0], header: true) } }
                }
                ForEach(table.rows.indices, id: \.self) { row in
                    GridRow { ForEach(0..<table.columns, id: \.self) { cell(table.rows[row][safe: $0], column: $0, width: widths[$0], header: false) } }
                }
            }
            // Always its natural height (#301). The scroll view measures the grid, then proposes that
            // height back; the grid shares a proposed height out evenly among its rows (the cells fill
            // their row's height), so short rows grew to that share while tall ones kept theirs, and
            // the last row ran past the scroll view's bottom edge and was cut off.
            .fixedSize(horizontal: false, vertical: true)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.35)))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .id(typeSize)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("markdownTable")
    }

    private func cell(_ text: AttributedString?, column: Int, width: CGFloat, header: Bool) -> some View {
        let horizontal: HorizontalAlignment, textAlignment: TextAlignment
        switch table.alignments[safe: column] ?? .leading {
        case .leading: horizontal = .leading; textAlignment = .leading
        case .center: horizontal = .center; textAlignment = .center
        case .trailing: horizontal = .trailing; textAlignment = .trailing
        }
        let alignment = SwiftUI.Alignment(horizontal: horizontal, vertical: .top)
        return MentionText(text ?? AttributedString())
            .font(header ? .callout.bold() : .callout)
            .multilineTextAlignment(textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: width - 2 * MarkdownTableLayout.padding, alignment: alignment)
            .padding(.horizontal, MarkdownTableLayout.padding).padding(.vertical, 6)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(header ? Color.secondary.opacity(0.12) : Color.clear)
            .overlay(Rectangle().strokeBorder(Color.secondary.opacity(0.2), lineWidth: 0.5))
    }
}

/// Column widths for a table: each column as wide as its widest cell on one line,
/// up to `maxColumn`, past which its cells wrap.
enum MarkdownTableLayout {
    static let maxColumn: CGFloat = 230
    static let minColumn: CGFloat = 44
    static let padding: CGFloat = 8

    static func columnWidths(_ table: MarkdownTable) -> [CGFloat] {
        (0..<table.columns).map { column in
            let cells = [table.header[safe: column].map { ($0, true) }].compactMap { $0 } + table.rows.compactMap { $0[safe: column].map { ($0, false) } }
            let widest = cells.map { width(of: $0.0, bold: $0.1) }.max() ?? 0
            return min(maxColumn, max(minColumn, (widest + 2 * padding).rounded(.up)))
        }
    }

    /// The text's width on one line in the callout style (code in its monospaced font).
    static func width(of text: AttributedString, bold: Bool) -> CGFloat {
        let base = UIFont.preferredFont(forTextStyle: .callout)
        let regular = bold ? UIFont.systemFont(ofSize: base.pointSize, weight: .semibold) : base
        let code = UIFont.monospacedSystemFont(ofSize: base.pointSize, weight: bold ? .semibold : .regular)
        let measured = NSMutableAttributedString()
        for run in text.runs {
            let isCode = run.inlinePresentationIntent?.contains(.code) == true
            let isBold = bold || run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
            let font = isCode ? code : isBold ? UIFont.systemFont(ofSize: base.pointSize, weight: .semibold) : regular
            measured.append(NSAttributedString(string: String(text[run.range].characters), attributes: [.font: font]))
        }
        // A little room for rounding between UIKit's and SwiftUI's text measurement.
        return measured.boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude), options: [.usesLineFragmentOrigin], context: nil).width + 4
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
