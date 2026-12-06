import Foundation

/// An optional picture of the changed components in a guided review's summary
/// (#188 round 2). The agent sends nodes and edges with `ymux_save_review_guide`;
/// ymux checks them, lays them out in layers and draws an SVG itself, so the agent
/// never writes markup or code that runs. A node with a step links to it.
public struct ReviewDiagram: Codable, Equatable, Sendable {
    public struct Node: Codable, Equatable, Sendable {
        public var id: String
        public var label: String
        /// new, changed, existing or external (see `kinds`).
        public var kind: String?
        /// The step that covers this component's code, by step ID.
        public var stepID: String?
        public var group: String?
        public init(id: String, label: String, kind: String? = nil, stepID: String? = nil, group: String? = nil) {
            self.id = id; self.label = label; self.kind = kind; self.stepID = stepID; self.group = group
        }
    }
    public struct Edge: Codable, Equatable, Sendable {
        public var from: String
        public var to: String
        public var label: String?
        public init(from: String, to: String, label: String? = nil) { self.from = from; self.to = to; self.label = label }
    }
    public struct Group: Codable, Equatable, Sendable {
        public var id: String
        public var label: String
        public init(id: String, label: String) { self.id = id; self.label = label }
    }
    public var nodes: [Node]
    public var edges: [Edge] = []
    public var groups: [Group] = []
    public init(nodes: [Node], edges: [Edge] = [], groups: [Group] = []) { self.nodes = nodes; self.edges = edges; self.groups = groups }

    public static let nodeLimit = 40, edgeLimit = 80, groupLimit = 10
    public static let idLimit = 40, labelLimit = 80, edgeLabelLimit = 40
    /// Node kinds and their legend text.
    public static let kinds: [(name: String, legend: String)] = [("new", "New"), ("changed", "Changed"), ("existing", "Unchanged"), ("external", "Outside this change")]

    // MARK: Reading the tool's argument

    /// Reads and checks `ymux_save_review_guide`'s `diagram`. Steps are numbers in
    /// the saved version (1...stepCount); the result holds them as numbers until
    /// `linked(to:)`. An absent or null value is `.absent`; no nodes removes it.
    public enum Parsed { case absent, removed, diagram(ReviewDiagram, steps: [Int?]) }

    public static func parse(_ value: Any?, stepCount: Int) -> (parsed: Parsed, errors: [String]) {
        guard let value, !(value is NSNull) else { return (.absent, []) }
        guard let object = value as? Object else { return (.absent, ["diagram must be an object with nodes, and optionally edges and groups"]) }
        var errors: [String] = []
        func list(_ key: String) -> [Object]? {
            guard let raw = object[key], !(raw is NSNull) else { return [] }
            guard let items = raw as? [Object] else { errors.append("diagram: \(key) must be an array of objects"); return nil }
            return items
        }
        for key in object.keys where !["nodes", "edges", "groups"].contains(key) { errors.append("diagram: unknown field \(key); use nodes, edges and groups") }
        let nodeItems = list("nodes") ?? [], edgeItems = list("edges") ?? [], groupItems = list("groups") ?? []
        if nodeItems.isEmpty {
            if !edgeItems.isEmpty || !groupItems.isEmpty { errors.append("diagram: edges and groups need nodes") }
            return (errors.isEmpty ? .removed : .absent, errors)
        }
        if nodeItems.count > nodeLimit { errors.append("diagram: at most \(nodeLimit) nodes; show the components the reader needs, not every file") }
        if edgeItems.count > edgeLimit { errors.append("diagram: at most \(edgeLimit) edges") }
        if groupItems.count > groupLimit { errors.append("diagram: at most \(groupLimit) groups") }
        func name(_ item: Object, _ key: String, limit: Int, what: String) -> String? {
            let text = (item[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty, text.count <= limit else { errors.append("diagram: \(what) must be 1–\(limit) characters"); return nil }
            return text
        }
        var groups: [Group] = []
        for (i, item) in groupItems.prefix(groupLimit).enumerated() {
            guard let id = name(item, "id", limit: idLimit, what: "group \(i + 1)'s id"), let label = name(item, "label", limit: labelLimit, what: "group \(i + 1)'s label") else { continue }
            if groups.contains(where: { $0.id == id }) { errors.append("diagram: group id \(id) is used twice"); continue }
            groups.append(Group(id: id, label: label))
        }
        var nodes: [Node] = [], steps: [Int?] = []
        for (i, item) in nodeItems.prefix(nodeLimit).enumerated() {
            guard let id = name(item, "id", limit: idLimit, what: "node \(i + 1)'s id") else { continue }
            guard let label = name(item, "label", limit: labelLimit, what: "node \(id)'s label") else { continue }
            if nodes.contains(where: { $0.id == id }) { errors.append("diagram: node id \(id) is used twice"); continue }
            var node = Node(id: id, label: label)
            if let kind = item["kind"], !(kind is NSNull) {
                if let kind = kind as? String, kinds.contains(where: { $0.name == kind }) { node.kind = kind }
                else { errors.append("diagram: node \(id)'s kind must be one of " + kinds.map(\.name).joined(separator: ", ")) }
            }
            var step: Int?
            if let value = item["step"], !(value is NSNull) {
                if let number = value as? Int, (1...max(stepCount, 1)).contains(number), number <= stepCount { step = number }
                else { errors.append("diagram: node \(id)'s step must be a step number from 1 to \(stepCount)") }
            }
            if let group = item["group"], !(group is NSNull) {
                if let group = group as? String, groups.contains(where: { $0.id == group }) { node.group = group }
                else { errors.append("diagram: node \(id)'s group must be the id of one of the diagram's groups") }
            }
            nodes.append(node); steps.append(step)
        }
        var edges: [Edge] = []
        let ids = Set(nodes.map(\.id))
        for (i, item) in edgeItems.prefix(edgeLimit).enumerated() {
            guard let from = item["from"] as? String, let to = item["to"] as? String, ids.contains(from), ids.contains(to) else {
                errors.append("diagram: edge \(i + 1)'s from and to must be node ids"); continue
            }
            guard from != to else { errors.append("diagram: edge \(i + 1) goes from \(from) to itself"); continue }
            var label: String?
            if let value = item["label"], !(value is NSNull) {
                let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if text.count > edgeLabelLimit { errors.append("diagram: edge \(i + 1)'s label must be at most \(edgeLabelLimit) characters") } else if !text.isEmpty { label = text }
            }
            let edge = Edge(from: from, to: to, label: label)
            if !edges.contains(edge) { edges.append(edge) }
        }
        return (errors.isEmpty ? .diagram(ReviewDiagram(nodes: nodes, edges: edges, groups: groups.filter { g in nodes.contains { $0.group == g.id } }), steps: steps) : .absent, errors)
    }

    /// This diagram with nodes linked to `steps` (index-aligned step numbers).
    public func linked(_ numbers: [Int?], to steps: [ReviewStep]) -> ReviewDiagram {
        var copy = self
        for i in copy.nodes.indices { copy.nodes[i].stepID = i < numbers.count ? numbers[i].flatMap { steps.indices.contains($0 - 1) ? steps[$0 - 1].id : nil } : nil }
        return copy
    }

    /// Kept for a revision that didn't send one: links to steps the revision
    /// doesn't continue are dropped.
    public func carried(to steps: [ReviewStep]) -> ReviewDiagram {
        var copy = self
        let ids = Set(steps.map(\.id))
        for i in copy.nodes.indices where copy.nodes[i].stepID.map(ids.contains) == false { copy.nodes[i].stepID = nil }
        return copy
    }

    /// The diagram's content as text, for the summary's viewed fingerprint.
    var fingerprintText: String {
        (nodes.map { [$0.id, $0.label, $0.kind ?? "", $0.stepID ?? "", $0.group ?? ""].joined(separator: "\u{2}") }
            + edges.map { $0.from + "\u{3}" + $0.to + "\u{3}" + ($0.label ?? "") }
            + groups.map { $0.id + "\u{3}" + $0.label }).joined(separator: "\u{4}")
    }

    // MARK: Layout

    public struct Box: Equatable, Sendable {
        public var x: Double, y: Double, width: Double, height: Double
        public var maxX: Double { x + width }
        public var maxY: Double { y + height }
        public func intersects(_ other: Box) -> Bool { x < other.maxX && other.x < maxX && y < other.maxY && other.y < maxY }
    }
    public struct Layout: Equatable, Sendable {
        /// Index-aligned with the diagram's nodes.
        public var nodes: [Box]
        public var lines: [[String]]
        /// Each node's layer, top first.
        public var layers: [Int]
        public var edges: [(path: String, label: String?, labelAt: (x: Double, y: Double))] = []
        public var groups: [(group: Int, box: Box)] = []
        public var width: Double, height: Double
        public static func == (a: Layout, b: Layout) -> Bool { a.nodes == b.nodes && a.layers == b.layers && a.edges.map(\.path) == b.edges.map(\.path) && a.width == b.width && a.height == b.height }
    }

    static let margin = 12.0, layerGap = 64.0, nodeGap = 22.0, bandGap = 36.0, groupPad = 12.0, groupLabel = 18.0
    static let lineHeight = 17.0, stepLine = 15.0, padX = 12.0, padY = 9.0, minWidth = 84.0, wrapWidth = 176.0

    /// A layered layout, top to bottom along the edges: cycles are broken by
    /// reversing back edges, nodes go in the layer after their furthest
    /// predecessor, each group gets its own column band so group boxes never
    /// overlap, and rows are ordered by the barycenter of their neighbours.
    public func layout() -> Layout {
        let n = nodes.count
        let index = Dictionary(nodes.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        let valid = edges.filter { index[$0.from] != nil && index[$0.to] != nil && $0.from != $0.to }
        let pairs = valid.map { (index[$0.from]!, index[$0.to]!) }
        // Break cycles: an edge back to a node on the DFS stack is laid out reversed.
        var state = [Int](repeating: 0, count: n), reversed = [Bool](repeating: false, count: pairs.count)
        var out = [[Int]](repeating: [], count: n)
        for (k, pair) in pairs.enumerated() { out[pair.0].append(k) }
        func visit(_ v: Int) {
            state[v] = 1
            for k in out[v] {
                let w = pairs[k].1
                if state[w] == 1 { reversed[k] = true } else if state[w] == 0 { visit(w) }
            }
            state[v] = 2
        }
        for v in 0..<n where state[v] == 0 { visit(v) }
        let directed = pairs.enumerated().map { reversed[$0.offset] ? ($0.element.1, $0.element.0) : $0.element }
        // Longest-path layers.
        var layer = [Int](repeating: 0, count: n), indegree = [Int](repeating: 0, count: n)
        var successors = [[Int]](repeating: [], count: n), predecessors = [[Int]](repeating: [], count: n)
        for (a, b) in directed { successors[a].append(b); predecessors[b].append(a); indegree[b] += 1 }
        var queue = (0..<n).filter { indegree[$0] == 0 }, head = 0
        while head < queue.count {
            let v = queue[head]; head += 1
            for w in successors[v] { layer[w] = max(layer[w], layer[v] + 1); indegree[w] -= 1; if indegree[w] == 0 { queue.append(w) } }
        }
        let layerCount = (layer.max() ?? 0) + 1
        // Sizes.
        let lines = nodes.map { Self.wrap($0.label) }
        let widths = lines.map { max(Self.minWidth, ($0.map(Self.textWidth).max() ?? 0) + 2 * Self.padX) }
        let heights = nodes.indices.map { 2 * Self.padY + Double(lines[$0].count) * Self.lineHeight + (nodes[$0].stepID == nil ? 0 : Self.stepLine) }
        // Bands: each group in order, then the ungrouped nodes.
        let groupIDs = groups.map(\.id)
        var bands: [String?] = groupIDs.filter { g in nodes.contains { $0.group == g } }.map { $0 }
        if nodes.contains(where: { $0.group.map(groupIDs.contains) != true }) { bands.append(nil) }
        let band: [Int] = nodes.map { node in
            let own: String? = node.group.flatMap { groupIDs.contains($0) ? $0 : nil }
            return bands.firstIndex { $0 == own } ?? bands.count - 1
        }
        var rows = [[[Int]]](repeating: [[Int]](repeating: [], count: bands.count), count: layerCount)
        for v in 0..<n { rows[layer[v]][band[v]].append(v) }
        let grouped = bands.contains { $0 != nil }
        func rowWidth(_ cell: [Int]) -> Double {
            let sum: Double = cell.reduce(0.0) { $0 + widths[$1] }
            return sum + Self.nodeGap * Double(max(0, cell.count - 1))
        }
        let bandWidths: [Double] = bands.indices.map { b in rows.map { rowWidth($0[b]) }.max() ?? 0 }
        var bandX: [Double] = [], cursor = Self.margin
        for b in bands.indices {
            let padded = bands[b] != nil
            if padded { cursor += Self.groupPad }
            bandX.append(cursor)
            cursor += bandWidths[b] + (padded ? Self.groupPad : 0) + Self.bandGap
        }
        let width = cursor - Self.bandGap + Self.margin
        let layerHeights = rows.map { row in row.flatMap { $0 }.map { heights[$0] }.max() ?? 0 }
        var layerY: [Double] = [], y = Self.margin + (grouped ? Self.groupPad + Self.groupLabel : 0)
        for h in layerHeights { layerY.append(y); y += h + Self.layerGap }
        let height = y - Self.layerGap + Self.margin + (grouped ? Self.groupPad : 0)
        var x = [Double](repeating: 0, count: n)
        func place() {
            for row in rows {
                for (b, cell) in row.enumerated() {
                    let used = rowWidth(cell)
                    var cx = bandX[b] + (bandWidths[b] - used) / 2
                    for v in cell { x[v] = cx; cx += widths[v] + Self.nodeGap }
                }
            }
        }
        place()
        // Barycenter sweeps, down then up.
        for sweep in 0..<8 {
            let down = sweep % 2 == 0
            for l in (down ? Array(0..<layerCount) : Array((0..<layerCount).reversed())) {
                for b in bands.indices {
                    let cell = rows[l][b]
                    guard cell.count > 1 else { continue }
                    let centre = { (v: Int) in x[v] + widths[v] / 2 }
                    let keyed = cell.enumerated().map { offset, v -> (Int, Double, Int) in
                        let neighbours = down ? predecessors[v] : successors[v]
                        let value = neighbours.isEmpty ? centre(v) : neighbours.map(centre).reduce(0, +) / Double(neighbours.count)
                        return (v, value, offset)
                    }
                    rows[l][b] = keyed.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.2 < $1.2 }.map(\.0)
                }
                place()
            }
        }
        let boxes = (0..<n).map { v in Box(x: x[v], y: layerY[layer[v]] + (layerHeights[layer[v]] - heights[v]) / 2, width: widths[v], height: heights[v]) }
        // Edges leave a node's bottom and enter the next one's top, spread along the side.
        var bottomPorts: [Int: [Int]] = [:], topPorts: [Int: [Int]] = [:]
        for (k, pair) in directed.enumerated() { bottomPorts[pair.0, default: []].append(k); topPorts[pair.1, default: []].append(k) }
        func port(_ v: Int, _ k: Int, _ ports: [Int: [Int]], other: (Int) -> Int) -> Double {
            let list = (ports[v] ?? []).sorted { boxes[other($0)].x + boxes[other($0)].width / 2 < boxes[other($1)].x + boxes[other($1)].width / 2 }
            let i = Double(list.firstIndex(of: k) ?? 0)
            return boxes[v].x + boxes[v].width * (i + 1) / Double(list.count + 1)
        }
        var edgePaths: [(path: String, label: String?, labelAt: (x: Double, y: Double))] = []
        for (k, pair) in directed.enumerated() {
            let (a, b) = pair
            let x1 = port(a, k, bottomPorts) { directed[$0].1 }, y1 = boxes[a].maxY
            let x2 = port(b, k, topPorts) { directed[$0].0 }, y2 = boxes[b].y
            let bend = max(24, (y2 - y1) / 2)
            let forward = "M\(Self.n(x1)),\(Self.n(y1)) C\(Self.n(x1)),\(Self.n(y1 + bend)) \(Self.n(x2)),\(Self.n(y2 - bend)) \(Self.n(x2)),\(Self.n(y2))"
            let backward = "M\(Self.n(x2)),\(Self.n(y2)) C\(Self.n(x2)),\(Self.n(y2 - bend)) \(Self.n(x1)),\(Self.n(y1 + bend)) \(Self.n(x1)),\(Self.n(y1))"
            edgePaths.append((reversed[k] ? backward : forward, valid[k].label, ((x1 + x2) / 2, (y1 + y2) / 2)))
        }
        var groupBoxes: [(Int, Box)] = []
        for (b, id) in bands.enumerated() {
            guard let id, let g = groups.firstIndex(where: { $0.id == id }) else { continue }
            let members = (0..<n).filter { band[$0] == b }
            let top = members.map { layerY[layer[$0]] }.min() ?? 0, bottom = members.map { layerY[layer[$0]] + layerHeights[layer[$0]] }.max() ?? 0
            groupBoxes.append((g, Box(x: bandX[b] - Self.groupPad, y: top - Self.groupPad - Self.groupLabel, width: bandWidths[b] + 2 * Self.groupPad, height: bottom - top + 2 * Self.groupPad + Self.groupLabel)))
        }
        return Layout(nodes: boxes, lines: lines, layers: layer, edges: edgePaths,
                      groups: groupBoxes.map { (group: $0.0, box: $0.1) }, width: width, height: height)
    }

    // MARK: SVG

    /// The diagram as inline SVG. `step` gives a linked node's step number and
    /// `link` its `ymux-review:` URL; all text is escaped. Colors come from the
    /// page's `.rd-…` classes, so it follows the theme.
    public func svg(step: (String) -> Int?, link: (String) -> String, escape: (String) -> String) -> String {
        let layout = layout()
        // Fits a narrower page down to 70% of its size, then scrolls sideways.
        let width = Self.n(layout.width), height = Self.n(layout.height)
        var s = "<svg class=\"rd\" xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(width) \(height)\" style=\"width:100%;max-width:\(width)px;min-width:\(Self.n(layout.width * 0.7))px;height:auto\" role=\"img\" aria-label=\"Diagram of the changed components\">"
        s += "<defs><marker id=\"rd-arrow\" viewBox=\"0 0 10 10\" refX=\"9\" refY=\"5\" markerWidth=\"7\" markerHeight=\"7\" orient=\"auto\"><path class=\"rd-head\" d=\"M0,0 L10,5 L0,10 z\"/></marker></defs>"
        for (g, box) in layout.groups {
            s += "<g class=\"rd-group\"><rect x=\"\(Self.n(box.x))\" y=\"\(Self.n(box.y))\" width=\"\(Self.n(box.width))\" height=\"\(Self.n(box.height))\" rx=\"10\"/>"
            s += "<text x=\"\(Self.n(box.x + 10))\" y=\"\(Self.n(box.y + 16))\">\(escape(groups[g].label))</text></g>"
        }
        for edge in layout.edges {
            s += "<path class=\"rd-edge\" d=\"\(edge.path)\" marker-end=\"url(#rd-arrow)\"/>"
            if let label = edge.label {
                let at = edge.labelAt
                let w = Self.textWidth(label) * 0.86 + 10
                s += "<g class=\"rd-elabel\"><rect x=\"\(Self.n(at.x - w / 2))\" y=\"\(Self.n(at.y - 9))\" width=\"\(Self.n(w))\" height=\"18\" rx=\"4\"/><text x=\"\(Self.n(at.x))\" y=\"\(Self.n(at.y + 4))\" text-anchor=\"middle\">\(escape(label))</text></g>"
            }
        }
        for (v, node) in nodes.enumerated() {
            let box = layout.nodes[v], number = node.stepID.flatMap(step)
            var g = "<g class=\"rd-node rd-\(node.kind ?? "plain")\(number == nil ? "" : " rd-linked")\">"
            if let number { g += "<title>Open step \(number)</title>" }
            g += "<rect x=\"\(Self.n(box.x))\" y=\"\(Self.n(box.y))\" width=\"\(Self.n(box.width))\" height=\"\(Self.n(box.height))\" rx=\"7\"/>"
            for (i, line) in layout.lines[v].enumerated() {
                g += "<text x=\"\(Self.n(box.x + box.width / 2))\" y=\"\(Self.n(box.y + Self.padY + 13 + Double(i) * Self.lineHeight))\" text-anchor=\"middle\">\(escape(line))</text>"
            }
            if let number {
                g += "<text class=\"rd-step\" x=\"\(Self.n(box.x + box.width / 2))\" y=\"\(Self.n(box.maxY - Self.padY - 2))\" text-anchor=\"middle\">Step \(number) ›</text>"
            }
            g += "</g>"
            // Page JavaScript is off; an SVG link is an ordinary link the app handles.
            s += number == nil ? g : "<a href=\"\(link(node.stepID!))\">" + g + "</a>"
        }
        return s + "</svg>"
    }

    // MARK: Text

    static func n(_ value: Double) -> String { String(format: "%.1f", value).replacingOccurrences(of: ".0", with: "") }
    static func wide(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD: return true
        default: return false
        }
    }
    /// An estimate of the label's width at 13px; the SVG can't measure text without script.
    static func textWidth(_ text: String) -> Double { text.unicodeScalars.reduce(0) { $0 + (wide($1) ? 13.5 : 7.3) } }

    /// Breaks a label into up to three lines at spaces, or between wide (CJK)
    /// characters; a word longer than a line is cut, and the rest ends in "…".
    static func wrap(_ label: String, maxLines: Int = 3) -> [String] {
        var tokens: [(text: String, space: Bool)] = [], word = "", wordSpace = false, pendingSpace = false
        func flush() { if !word.isEmpty { tokens.append((word, wordSpace)); word = "" } }
        for ch in label {
            if ch.isWhitespace { flush(); pendingSpace = true; continue }
            if ch.unicodeScalars.first.map(wide) == true { flush(); tokens.append((String(ch), pendingSpace)); pendingSpace = false; continue }
            if word.isEmpty { wordSpace = pendingSpace; pendingSpace = false }
            word.append(ch)
        }
        flush()
        var lines: [String] = [], line = ""
        for token in tokens {
            var text = token.text
            let joined = line.isEmpty ? text : line + (token.space ? " " : "") + text
            if textWidth(joined) <= wrapWidth { line = joined; continue }
            if !line.isEmpty { lines.append(line); line = "" }
            while textWidth(text) > wrapWidth {
                var cut = text.startIndex
                while cut < text.endIndex, textWidth(String(text[..<text.index(after: cut)])) <= wrapWidth { cut = text.index(after: cut) }
                if cut == text.startIndex { cut = text.index(after: cut) }
                lines.append(String(text[..<cut])); text = String(text[cut...])
            }
            line = text
        }
        if !line.isEmpty { lines.append(line) }
        if lines.count > maxLines {
            var last = lines[maxLines - 1]
            while !last.isEmpty, textWidth(last + "…") > wrapWidth { last.removeLast() }
            lines = Array(lines.prefix(maxLines - 1)) + [last + "…"]
        }
        return lines.isEmpty ? [""] : lines
    }
}
