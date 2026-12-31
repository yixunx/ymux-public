import Foundation
import YmuxProtocol

extension AgentFeedItem {
    func exceptionMetric(split: Int? = nil, grouped: Bool = false) -> String? {
        if let exitCode, exitCode != 0 { return "exit \(exitCode)" }
        if let split { return "≈" + InspectionCall.tokens(split) }
        if let delta = contextDelta, (contextDeltaTools ?? 1) == 1 || grouped { return "+\(InspectionCall.tokens(delta)) tokens" }
        if let durationMs, durationMs >= 10_000 { return InspectionCall.duration(durationMs) }
        return nil
    }
}

struct GroupMetrics {
    var split = [String: Int]()
    var label: String?

    init(_ rows: [FeedWorkRow]) {
        let tools = rows.filter { !$0.isThought }
        if let failure = tools.first(where: { ($0.item.exitCode ?? 0) != 0 }) {
            label = failure.item.exceptionMetric()
        }
        var biggest = 0
        for (index, row) in tools.enumerated() {
            guard let delta = row.item.contextDelta else { continue }
            biggest = max(biggest, delta)
            let count = row.item.contextDeltaTools ?? 1
            guard count > 1, index + 1 >= count else { continue }
            let group = tools[(index + 1 - count)...index]
            let sizes = group.map { $0.item.outputBytes ?? $0.item.output?.utf8.count ?? 0 }
            let total = sizes.reduce(0, +)
            if total > 0 {
                for (tool, size) in zip(group, sizes) {
                    split[tool.id] = Int((Double(delta) * Double(size) / Double(total)).rounded())
                }
            }
        }
        if label == nil, biggest > 0 { label = "+\(InspectionCall.tokens(biggest)) tokens" }
        if label == nil, let ms = tools.compactMap({ $0.item.durationMs }).max(), ms >= 10_000 { label = InspectionCall.duration(ms) }
    }
}

extension FeedWorkRow {
    func diagnostics(remote: Bool, stamp: FeedStamp) -> String {
        var facts = [String]()
        if item.hasKnownTimestamp, let start = stamp.full { facts.append("Started " + start) }
        if isThought { return facts.joined() }
        if let end = stamp.ended { facts.append("Ended " + end) }
        if let ms = item.durationMs { facts.append(InspectionCall.duration(ms)) }
        if let code = item.exitCode { facts.append("exit \(code)") }
        if let bytes = item.argumentBytes { facts.append("Arguments \(bytes) B (JSON)") }
        if let bytes = item.outputBytes { facts.append("Output \(bytes) B") }
        if let offset = item.readOffset { facts.append("Requested offset \(offset)") }
        if let limit = item.readLimit { facts.append("Limit \(limit) lines") }
        if item.outputTruncated == true {
            facts.append("Truncated")
            if !remote, item.outputFile == nil {
                let complete = outputPresentation.primaryAction?.kind == .openFullOutput
                facts.append(complete ? "Full output cached locally" : "Full output unavailable locally")
            }
        }
        if item.bypassRequested == true { facts.append("BypassSandbox requested") }
        if diff?.isApproximate == true { facts.append("Approximate diff") }
        if let delta = item.contextDelta {
            let scope = (item.contextDeltaTools ?? 1) > 1 ? "Batch" : "Context"
            facts.append("\(scope) +\(delta) tokens")
        }
        var lines = [facts.joined(separator: " · ")]
        if let d = item.decision {
            lines.append(["Approval: " + d.decision, d.source, d.risk, d.reason].compactMap { $0 }.joined(separator: " · "))
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
