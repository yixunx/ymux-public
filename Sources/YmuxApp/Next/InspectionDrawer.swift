import SwiftUI
import YmuxCore
import YmuxProtocol

struct InspectionTarget: Equatable {
    var tab = "context"
    var turn: String?
    var document: String?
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
    let target: InspectionTarget
    let close: () -> Void
    let jump: (String) -> Void
    @Environment(\.workspaceTheme) private var theme
    @State private var tab = ""
    @State private var sections: [InspectionSection] = []
    @State private var error: String?
    @State private var loading = true
    @State private var open = Set<Int>()
    private var current: String { tab.isEmpty ? target.tab : tab }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                ForEach(["context", "calls", "instructions"], id: \.self) { name in
                    Button(name.capitalized) { tab = name }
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
                CallList(section: section, focus: target.turn, jump: jump)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if current == "context" || error != nil {
                                summary(sections.filter { $0.shape == "facts" || $0.shape == "breakdown" }.compactMap(\.meter).first ?? channel.value ?? fallback)
                            }
                            if let error { Text(error).foregroundStyle(theme.secondaryTextColor) }
                            if loading { Text("Loading…").foregroundStyle(theme.mutedTextColor) }
                            ForEach(sections.indices, id: \.self) { index in
                                let section = sections[index]
                                if section.tab == current {
                                    sectionView(section, index: index).id(index)
                                }
                            }
                        }
                        .padding(16)
                    }
                    .onChange(of: sections) { _, values in
                        if let id = target.document, let index = values.firstIndex(where: { $0.itemID == id }) {
                            open.insert(index)
                            DispatchQueue.main.async { proxy.scrollTo(index, anchor: .top) }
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
            if sections.first?.tab != selected {
                sections = []
                open.removeAll()
            }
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

    @ViewBuilder private func sectionView(_ section: InspectionSection, index: Int) -> some View {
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
                    ToolBatchRow(call: call, compact: false, jump: jump)
                }
            }
        case "document":
            if let body = section.document {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button {
                            if !open.insert(index).inserted { open.remove(index) }
                        } label: {
                            HStack {
                                Image(systemName: open.contains(index) ? "chevron.down" : "chevron.right").font(.caption)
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
                    if open.contains(index) {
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
    let jump: (String) -> Void
    @Environment(\.workspaceTheme) private var theme
    @State private var expanded = false

    var body: some View {
        let batch = ToolBatch(call)
        if let first = batch.entries.first, let delta = call.delta {
            let multiple = batch.entries.count > 1
            let enabled = multiple || first.destination != nil
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    if multiple { expanded.toggle() }
                    else if let id = first.destination { jump(id) }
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
            if let id = entry.destination { jump(id) }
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
        .disabled(entry.destination == nil)
        .help([entry.displayTitle, entry.subtitle].compactMap { $0 }.joined(separator: "\n"))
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
    let focus: String?
    let jump: (String) -> Void
    @State private var earlier = 0
    @State private var later = 0
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        let page = CallPage(section.calls ?? [], focus: focus, earlier: earlier, later: later)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                key(.gray, "Cached")
                key(.blue, "Uncached")
                key(.orange, "Cache drop")
                Spacer()
                if page.range.lowerBound > 0 {
                    Button("Show earlier") { earlier += 12 }.foregroundStyle(theme.linkColor)
                }
            }.font(.caption).padding(12)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if let count = section.earlier, count > 0 { Text("Earlier: \(count) calls").foregroundStyle(theme.mutedTextColor) }
                        ForEach(page.range, id: \.self) { i in
                            let id = page.turns[i]
                            VStack(alignment: .leading, spacing: 7) {
                                HStack {
                                    Text("Turn \(page.groups[id]?.first?.turnNumber ?? i + 1)").fontWeight(.medium)
                                    Spacer()
                                    if let ms = page.groups[id]?.last?.turnDurationMs {
                                        Text(InspectionCall.duration(ms)).foregroundStyle(theme.mutedTextColor)
                                    }
                                }
                                ForEach(page.groups[id] ?? []) { call in
                                    CallBar(call: call, scale: page.scale, jump: jump)
                                }
                                Divider()
                            }.id(id)
                        }
                        if page.range.upperBound < page.turns.count {
                            Button("Show later") { later += 12 }.foregroundStyle(theme.linkColor)
                        }
                    }.padding(.horizontal, 16).padding(.bottom, 14)
                }
                .onAppear {
                    if let focus, page.turns.contains(focus) { DispatchQueue.main.async { proxy.scrollTo(focus, anchor: .top) } }
                    else if let last = page.turns.last { DispatchQueue.main.async { proxy.scrollTo(last, anchor: .bottom) } }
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
    let jump: (String) -> Void
    @Environment(\.workspaceTheme) private var theme
    @State private var expanded = false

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
            ToolBatchRow(call: call, compact: true, jump: jump)
            Button { expanded.toggle() } label: {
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
            if expanded { Text(details).font(.caption).foregroundStyle(theme.secondaryTextColor).textSelection(.enabled) }
        }
    }
}
