import SwiftUI
import YmuxCore
import YmuxProtocol

struct InspectionTarget: Equatable {
    var tab = "context"
    var turn: String?
    var document: String?
}

struct InspectionDrawerState: Equatable {
    var threadID = ""
    var tab = "context"
    var expandedBatches = Set<String>()
    var expandedMetrics = Set<String>()
    var expandedDocuments = Set<String>()
    var earlier = 0
    var later = 0
    var focusTurn: String?
    var focusDocument: String?
    var scrollTargetCallID: String?
    var lastVisitedToolID: String?

    mutating func focus(_ target: InspectionTarget) {
        tab = target.tab
        if tab == "calls" {
            focusTurn = target.turn
            scrollTargetCallID = nil
            earlier = 0
            later = 0
        } else if let id = target.document {
            expandedDocuments.insert(id)
            focusDocument = id
        }
    }

    mutating func remember(_ visit: InspectionVisit) {
        tab = visit.tab
        scrollTargetCallID = visit.callID
        lastVisitedToolID = visit.tool.id
    }
}

/// Keep just the jumpable entries in the order shown when the user left the drawer.
struct InspectionVisit: Equatable {
    struct Tool: Equatable {
        let id: String
        let title: String
        let size: String?
    }

    let tab: String
    let callID: String
    let context: String?
    let tools: [Tool]
    private(set) var index: Int
    var tool: Tool { tools[index] }

    init?(_ call: InspectionCall, tab: String, toolID: String) {
        let tools = ToolBatch(call).byOutput.compactMap { entry in
            entry.destination.map { Tool(id: $0, title: entry.displayTitle, size: entry.sizeLabel) }
        }
        guard let index = tools.firstIndex(where: { $0.id == toolID }) else { return nil }
        self.tab = tab
        callID = call.id
        if let turn = call.turnNumber, let step = call.callInTurn {
            context = "Turn \(turn) · Call \(step)"
        } else { context = nil }
        self.tools = tools
        self.index = index
    }

    func stepping(by offset: Int) -> Self {
        var next = self
        next.index = (index + offset % tools.count + tools.count) % tools.count
        return next
    }
}

/// Transient history belongs to the visible panel, independently of the saved drawer.
@MainActor @Observable final class InspectionNavigation: WorkspaceLocalHistory {
    var isOpen = false
    private(set) var visit: InspectionVisit?
    var activeVisit: InspectionVisit? { isOpen ? nil : visit }

    func jump(_ visit: InspectionVisit) {
        self.visit = visit
        isOpen = false
    }

    func canGo(forward: Bool) -> Bool { visit != nil && forward == isOpen }
    func move(forward: Bool) { isOpen = !forward }
    func dismiss() {
        visit = nil
        isOpen = false
    }
}

struct InspectionReturnBar: View {
    let visit: InspectionVisit
    let back: () -> Void
    let step: (InspectionVisit) -> Void
    let dismiss: () -> Void
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            Button(action: back) {
                Label(visit.tab.capitalized, systemImage: "arrow.left").labelStyle(.titleAndIcon)
            }
            .foregroundStyle(theme.linkColor).fixedSize()
            .help(Shortcuts.help("Back to \(visit.tab.capitalized)", .backArrow))
            if visit.tools.count > 1 {
                Divider().frame(height: 14)
                ViewThatFits(in: .horizontal) {
                    if let context = visit.context {
                        Text("\(context) · \(visit.index + 1) / \(visit.tools.count)").fixedSize()
                    }
                    Text("\(visit.index + 1) / \(visit.tools.count)").fixedSize()
                }.monospacedDigit().layoutPriority(1)
            }
            Text(visit.tool.title)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(visit.tool.title)
            if let size = visit.tool.size { Text(size).monospacedDigit().fixedSize() }
            if visit.tools.count > 1 {
                Button { step(visit.stepping(by: -1)) } label: { Image(systemName: "chevron.left").frame(width: 18, height: 20) }
                    .help("Previous tool").accessibilityLabel("Previous tool")
                Button { step(visit.stepping(by: 1)) } label: { Image(systemName: "chevron.right").frame(width: 18, height: 20) }
                    .help("Next tool").accessibilityLabel("Next tool")
            }
            Button(action: dismiss) { Image(systemName: "xmark").frame(width: 18, height: 20) }
                .help("Dismiss").accessibilityLabel("Dismiss tool navigation")
        }
        .lineLimit(1).buttonStyle(.plain).font(.system(size: 12))
        .foregroundStyle(theme.secondaryTextColor)
        .padding(.horizontal, 12).padding(.vertical, 5).background(theme.surfaceColor)
    }
}

struct MeterReading {
    let sample: ContextMeter
    let fresh: Int?
    var threshold: Int? { [sample.compactAt, fresh].compactMap { $0 }.filter { $0 > 0 }.min() }
    var warning: Bool {
        guard let threshold, let used = sample.used else { return false }
        return Double(used) >= Double(threshold) * 0.8
    }
    var remaining: String? {
        guard let threshold, let used = sample.used else { return nil }
        return "\(ContextUsage.label(max(0, threshold - used))) before " + (fresh == threshold ? "fresh lead" : "compaction")
    }
    var label: String {
        guard let used = sample.used else { return "Context" }
        let size = ContextUsage.label(used)
        guard let limit = sample.ceiling, limit > 0 else { return size + " tokens" }
        return size + " / " + ContextUsage.label(limit)
    }

    @ViewBuilder func bar(_ tint: Color) -> some View {
        if let ceiling = sample.ceiling, ceiling > 0, let used = sample.used {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(tint.opacity(0.17))
                    Capsule().fill(tint).frame(width: geo.size.width * min(1, CGFloat(used) / CGFloat(ceiling)))
                    if let threshold, threshold <= ceiling {
                        Rectangle().frame(width: 1.5, height: geo.size.height + 4)
                            .offset(x: geo.size.width * CGFloat(threshold) / CGFloat(ceiling) - 1)
                    }
                }
                .frame(height: geo.size.height)
            }
        }
    }
}

struct FeedMeter: View {
    @ObservedObject var channel: ContextMeterChannel
    let fallback: ContextMeter
    let fresh: Int?
    let action: () -> Void
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        let sample = channel.value.flatMap { $0.threadID == fallback.threadID ? $0 : nil } ?? fallback
        let reading = MeterReading(sample: sample, fresh: fresh)
        let tint = reading.warning ? theme.attentionColor : theme.mutedTextColor
        Button(action: action) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    if (sample.ceiling ?? 0) > 0, sample.used != nil { reading.bar(tint).frame(width: 36, height: 5) }
                    Text(reading.label)
                    if reading.warning, let remaining = reading.remaining { Text("· " + remaining) }
                }
                HStack(spacing: 6) {
                    if (sample.ceiling ?? 0) > 0, sample.used != nil { reading.bar(tint).frame(width: 36, height: 5) }
                    Text(reading.label)
                }
                Text(reading.label)
            }
            .monospacedDigit().foregroundStyle(tint).lineLimit(1)
        }
        .buttonStyle(.plain)
        .help([sample.basis, reading.remaining, "Inspect context, calls and instructions"].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityIdentifier("feed-context-meter")
    }
}

struct InspectionDrawer: View {
    let host: any WorkspaceHost
    let session: Session
    @ObservedObject var channel: ContextMeterChannel
    let fallback: ContextMeter
    let fresh: Int?
    @Binding var state: InspectionDrawerState
    let close: () -> Void
    let jump: (InspectionVisit) -> Void
    @Environment(\.workspaceTheme) private var theme
    @State private var sections: [InspectionSection] = []
    @State private var error: String?
    @State private var loading = true
    private var current: String { state.tab }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                ForEach(["context", "calls", "instructions"], id: \.self) { name in
                    Button(name.capitalized) { state.tab = name }
                        .fontWeight(name == current ? .semibold : .regular)
                        .foregroundStyle(name == current ? theme.linkColor : theme.secondaryTextColor)
                        .accessibilityIdentifier("inspect-" + name)
                }
                Spacer(minLength: 2)
                Button(action: close) { Image(systemName: "xmark").padding(4) }
                    .keyboardShortcut(.cancelAction).help("Close (Esc)")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            if current == "calls", let section = sections.first(where: { $0.tab == current && $0.shape == "ledger" }) {
                CallList(section: section, state: $state, jump: jump)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if current == "context" || error != nil {
                                summary(sections.filter { $0.shape == "facts" || $0.shape == "breakdown" }.compactMap(\.meter).first ?? channel.value ?? fallback)
                            }
                            if let error { Text(error).foregroundStyle(theme.secondaryTextColor) }
                            if loading { Text("Loading…").foregroundStyle(theme.mutedTextColor) }
                            ForEach(sections.indices, id: \.self) { index in
                                let section = sections[index]
                                if section.tab == current {
                                    sectionView(section).id(index)
                                }
                            }
                        }
                        .padding(16)
                    }
                    // Only restore when this tab loads, never when new usage arrives.
                    .onChange(of: sections.first?.tab) { _, loaded in
                        guard loaded == current else { return }
                        if current == "context", let id = state.scrollTargetCallID {
                            proxy.scrollTo(id, anchor: .top)
                        } else if let id = state.focusDocument, let index = sections.firstIndex(where: { $0.itemID == id }) {
                            proxy.scrollTo(index, anchor: .top)
                        }
                    }
                }
            }
        }
        .font(.system(size: 12)).buttonStyle(.plain).foregroundStyle(theme.textColor)
        .background { theme.backgroundColor.shadow(color: .black.opacity(0.12), radius: 9, y: -4) }
        .overlay(alignment: .top) { Divider() }
        .task(id: current + (current == "instructions" ? "" : channel.value?.callID ?? "")) {
            let selected = current
            loading = true
            error = nil
            if sections.first?.tab != selected { sections = [] }
            do {
                let response = try await host.inspectSession(.init(sessionID: session.id, threadID: session.threadID, tab: selected))
                guard !Task.isCancelled else { return }
                sections = response.sections
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }

    private func summary(_ sample: ContextMeter) -> some View {
        let reading = MeterReading(sample: sample, fresh: fresh)
        let tint = reading.warning ? theme.attentionColor : theme.linkColor
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(reading.label).font(.system(size: 17, weight: .medium).monospacedDigit())
                Spacer()
                if sample.used != nil { badge(sample.estimated == true ? "estimated" : "reported") }
            }
            if sample.used != nil, (sample.ceiling ?? 0) > 0 { reading.bar(tint).frame(height: 7) }
            Text([sample.basis, reading.remaining].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(theme.secondaryTextColor)
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(theme.secondaryTextColor)
            .padding(.horizontal, 6).padding(.vertical, 2).background(theme.raisedColor, in: Capsule())
    }

    @ViewBuilder private func sectionView(_ section: InspectionSection) -> some View {
        switch section.shape {
        case "facts", "breakdown":
            if let facts = section.facts, !facts.isEmpty {
                let scale = max(facts.map(\.value).max() ?? 0, 1)
                VStack(alignment: .leading, spacing: 8) {
                    HStack { Text(section.title).fontWeight(.medium); Spacer(); badge(section.precision) }
                    ForEach(facts.sorted { $0.value > $1.value }, id: \.name) { fact in
                        HStack {
                            Text(fact.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            if section.shape == "breakdown" {
                                GeometryReader { geo in
                                    Capsule().fill(theme.linkColor.opacity(0.68))
                                        .frame(width: geo.size.width * CGFloat(fact.value) / CGFloat(scale))
                                }.frame(height: 5)
                            }
                            Text(InspectionCall.tokens(fact.value)).monospacedDigit().frame(width: 56, alignment: .trailing)
                        }.foregroundStyle(theme.secondaryTextColor)
                    }
                }
            }
        case "ledger":
            if let calls = section.calls {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(section.title).fontWeight(.medium)
                        badge(section.precision)
                    }
                    Text("Each row groups tool results sent together to one model call. +tokens shows the net increase for that call.")
                        .font(.caption).foregroundStyle(theme.secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(calls) { call in
                    ToolBatchRow(call: call, compact: false, state: $state, jump: jump).id(call.id)
                }
            }
        case "document":
            if let body = section.document {
                let key = section.itemID ?? section.title + ":" + (section.source ?? "")
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button {
                            state.expandedDocuments.formSymmetricDifference([key])
                        } label: {
                            HStack {
                                Image(systemName: state.expandedDocuments.contains(key) ? "chevron.down" : "chevron.right").font(.caption)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(section.title).fontWeight(.medium)
                                    Text([section.source, section.precision].compactMap { $0 }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(theme.secondaryTextColor)
                                }
                                Spacer()
                                Text("\(body.utf8.count) B").monospacedDigit().foregroundStyle(theme.mutedTextColor)
                                    .help("\(body.count) characters")
                            }.contentShape(Rectangle())
                        }
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(body, forType: .string)
                        } label: { Image(systemName: "doc.on.doc").foregroundStyle(theme.linkColor) }.help("Copy")
                    }
                    if state.expandedDocuments.contains(key) {
                        Text(verbatim: body).font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10).background(theme.surfaceColor, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        default: EmptyView()
        }
    }
}

extension InspectionCallTool {
    var displayName: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? "Tool" }
    var displayTitle: String { title.flatMap { $0.isEmpty ? nil : $0 } ?? displayName }
    var destination: String? { canJump == true ? id : nil }
    var sizeLabel: String? {
        guard let bytes = outputBytes else { return nil }
        if bytes < 1_000 { return "\(bytes) B" }
        if bytes < 1_000_000 { return String(format: "%.1f KB", Double(bytes) / 1_000) }
        return String(format: "%.1f MB", Double(bytes) / 1_000_000)
    }
}

struct ToolBatch {
    let entries: [InspectionCallTool]

    init(_ call: InspectionCall) {
        // Older hosts sent only the last result's ID. Never link other rows to it.
        let names = call.tools ?? []
        entries = call.toolEntries ?? names.enumerated().map { index, name in
            let ids = call.toolIDs ?? []
            let id = ids.indices.contains(index) ? ids[index] : (index == names.count - 1 ? call.toolID : nil)
            return InspectionCallTool(id: id, name: name, canJump: id != nil)
        }
    }

    var summary: String {
        if entries.count == 1 { return entries[0].displayTitle }
        var order = [String](), counts = [String: Int]()
        for entry in entries {
            let name = entry.displayName
            if counts[name] == nil { order.append(name) }
            counts[name, default: 0] += 1
        }
        return order.map { name in
            let count = counts[name, default: 0]
            return count > 1 ? "\(count)× \(name)" : name
        }.joined(separator: ", ")
    }

    var byOutput: [InspectionCallTool] {
        entries.sorted { ($0.outputBytes ?? -1) > ($1.outputBytes ?? -1) }
    }
}

private struct ToolBatchRow: View {
    let call: InspectionCall
    let compact: Bool
    @Binding var state: InspectionDrawerState
    let jump: (InspectionVisit) -> Void
    @Environment(\.workspaceTheme) private var theme

    private func select(_ entry: InspectionCallTool) {
        if let id = entry.destination, let visit = InspectionVisit(call, tab: state.tab, toolID: id) {
            jump(visit)
        }
    }

    var body: some View {
        let expanded = state.expandedBatches.contains(call.id)
        let batch = ToolBatch(call)
        if let first = batch.entries.first, let delta = call.delta {
            let multiple = batch.entries.count > 1
            let enabled = multiple || first.destination != nil
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    if multiple { state.expandedBatches.formSymmetricDifference([call.id]) }
                    else { select(first) }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(batch.summary).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            Text("+" + InspectionCall.tokens(delta)).monospacedDigit().fixedSize()
                            if multiple {
                                Image(systemName: expanded ? "chevron.down" : "chevron.right").frame(width: 12)
                            } else {
                                arrow(first)
                            }
                        }
                        .foregroundStyle(enabled ? theme.linkColor : theme.textColor)
                        if !compact {
                            HStack(spacing: 4) {
                                if let turn = call.turnNumber, let step = call.callInTurn {
                                    Text("Turn \(turn) · Call \(step)").fixedSize()
                                }
                                if multiple {
                                    Text("· \(batch.entries.count) tools")
                                } else if let size = first.sizeLabel {
                                    Text("· \(size) output")
                                }
                            }.font(.caption).foregroundStyle(theme.secondaryTextColor)
                            if !multiple { subtitle(first) }
                        }
                    }.contentShape(Rectangle())
                }
                .background { if !multiple { visitedMark(first) } }
                .disabled(!enabled)
                .help(multiple ? batch.summary : [batch.summary, first.subtitle].compactMap { $0 }.joined(separator: "\n"))
                if multiple && expanded {
                    let entries = batch.byOutput
                    VStack(alignment: .leading, spacing: 9) {
                        if entries.first?.outputBytes != nil {
                            Text("Sorted by output size").font(.caption).foregroundStyle(theme.secondaryTextColor)
                        }
                        ForEach(entries.indices, id: \.self) { index in
                            detail(entries[index])
                        }
                    }
                    .padding(10).background(theme.surfaceColor, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private func detail(_ entry: InspectionCallTool) -> some View {
        Button {
            select(entry)
        } label: {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.displayTitle).lineLimit(1)
                        .foregroundStyle(entry.destination == nil ? theme.textColor : theme.linkColor)
                    subtitle(entry)
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let size = entry.sizeLabel { Text(size).monospacedDigit().fixedSize() }
                arrow(entry)
            }.contentShape(Rectangle())
        }
        .background { visitedMark(entry) }
        .disabled(entry.destination == nil)
        .help([entry.displayTitle, entry.subtitle].compactMap { $0 }.joined(separator: "\n"))
    }

    @ViewBuilder private func visitedMark(_ entry: InspectionCallTool) -> some View {
        if let id = entry.destination, id == state.lastVisitedToolID {
            RoundedRectangle(cornerRadius: 5).fill(theme.linkColor.opacity(0.12)).padding(-4)
        }
    }

    private func arrow(_ entry: InspectionCallTool) -> some View {
        Image(systemName: "arrow.up.right").foregroundStyle(theme.linkColor).frame(width: 12)
            .opacity(entry.destination == nil ? 0 : 1)
    }

    @ViewBuilder private func subtitle(_ entry: InspectionCallTool) -> some View {
        if let text = entry.subtitle, !text.isEmpty {
            Text(text).font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(theme.secondaryTextColor)
        }
    }
}

struct CallPage {
    let turns: [String]
    let groups: [String: [InspectionCall]]
    let range: Range<Int>
    let scale: Int
    init(_ calls: [InspectionCall], focus: String?, earlier: Int, later: Int) {
        var seen = Set<String>()
        let ids = calls.map(\.turnID).filter { seen.insert($0).inserted }
        turns = ids
        groups = Dictionary(grouping: calls, by: \.turnID)
        scale = max(1, calls.map(\.prompt).max() ?? 0)
        let center = focus.flatMap { ids.firstIndex(of: $0) }
        let end = min(ids.count, max(12, (center ?? ids.count) + 6))
        range = max(0, end - 12 - earlier)..<min(ids.count, end + later)
    }
}

private struct CallList: View {
    let section: InspectionSection
    @Binding var state: InspectionDrawerState
    let jump: (InspectionVisit) -> Void
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        let calls = section.calls ?? []
        let target = calls.first { $0.id == state.scrollTargetCallID }
        let page = CallPage(calls, focus: target?.turnID ?? state.focusTurn, earlier: state.earlier, later: state.later)
        // Give each call a direct lazy-stack anchor, even deep inside a long turn.
        let visible = page.range.flatMap { page.groups[page.turns[$0]] ?? [] }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                key(.gray, "Cached")
                key(.blue, "Uncached")
                key(.orange, "Cache drop")
                Spacer()
                if page.range.lowerBound > 0 {
                    Button("Show earlier") { state.earlier += 12 }.foregroundStyle(theme.linkColor)
                }
            }.font(.caption).padding(12)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if let count = section.earlier, count > 0 { Text("Earlier: \(count) calls").foregroundStyle(theme.mutedTextColor) }
                        ForEach(visible) { call in
                            let id = call.turnID
                            VStack(alignment: .leading, spacing: 7) {
                                if page.groups[id]?.first?.id == call.id {
                                    HStack {
                                        Text("Turn \(call.turnNumber ?? (page.turns.firstIndex(of: id) ?? 0) + 1)").fontWeight(.medium)
                                        Spacer()
                                        if let ms = page.groups[id]?.last?.turnDurationMs {
                                            Text(InspectionCall.duration(ms)).foregroundStyle(theme.mutedTextColor)
                                        }
                                    }
                                }
                                CallBar(call: call, scale: page.scale, state: $state, jump: jump)
                                if page.groups[id]?.last?.id == call.id { Divider() }
                            }.id(call.id)
                        }
                        if page.range.upperBound < page.turns.count {
                            Button("Show later") { state.later += 12 }.foregroundStyle(theme.linkColor)
                        }
                    }.padding(.horizontal, 16).padding(.bottom, 14)
                }
                .onAppear {
                    if let id = target?.id ?? state.focusTurn.flatMap({ page.groups[$0]?.first?.id }) {
                        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .top) }
                    } else if let last = calls.last {
                        DispatchQueue.main.async { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
        }
    }
    private func key(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 4) { Circle().fill(color).frame(width: 7, height: 7); Text(label) }
    }
}

private struct CallBar: View {
    let call: InspectionCall
    let scale: Int
    @Binding var state: InspectionDrawerState
    let jump: (InspectionVisit) -> Void
    @Environment(\.workspaceTheme) private var theme

    private var details: String {
        var parts = ["\(call.prompt) input", "\(call.output) output"]
        if let read = call.cacheRead { parts.append("\(read) cached") }
        if let write = call.cacheWrite { parts.append("\(write) written") }
        if let reasoning = call.reasoning { parts.append("\(reasoning) reasoning") }
        if let ttft = call.ttftMs { parts.append("\(ttft)ms to first token") }
        if let stop = call.stop { parts.append(stop) }
        if let cost = call.cost { parts.append(String(format: "$%.4f", cost) + (call.costReported == true ? " reported" : " estimated")) }
        return parts.joined(separator: " · ") + (call.drop.map { "\n" + $0.explanation } ?? "")
    }

    var body: some View {
        let cached = max(0, min(call.prompt, call.cacheRead ?? 0))
        let drop = min(call.prompt - cached, call.drop?.uncached ?? 0)
        VStack(alignment: .leading, spacing: 5) {
            ToolBatchRow(call: call, compact: true, state: $state, jump: jump)
            Button { state.expandedMetrics.formSymmetricDifference([call.id]) } label: {
                HStack {
                    GeometryReader { geo in
                        let unit = geo.size.width / CGFloat(scale)
                        HStack(spacing: 0) {
                            Color.gray.opacity(0.7).frame(width: unit * CGFloat(cached))
                            Color.blue.frame(width: unit * CGFloat(call.prompt - cached - drop))
                            Color.orange.frame(width: unit * CGFloat(drop))
                        }.clipShape(Capsule())
                    }.frame(height: 7)
                    Text(InspectionCall.tokens(call.prompt)).frame(width: 55, alignment: .trailing)
                    Text(InspectionCall.tokens(call.output) + " out").foregroundStyle(theme.secondaryTextColor)
                        .frame(width: 72, alignment: .trailing)
                }.monospacedDigit().contentShape(Rectangle())
            }.help(details)
            if let drop = call.drop {
                Text(drop.label).foregroundStyle(theme.attentionColor).help(drop.explanation)
                Text(drop.explanation).font(.caption).foregroundStyle(theme.secondaryTextColor)
            }
            if state.expandedMetrics.contains(call.id) { Text(details).font(.caption).foregroundStyle(theme.secondaryTextColor).textSelection(.enabled) }
        }
    }
}
