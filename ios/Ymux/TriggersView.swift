import SwiftUI
import UIKit
import YmuxProtocol

/// A trigger's card to open: a version (one waiting for approval, from a link), or the
/// trigger's current version.
struct TriggerRoute: Hashable { var id: String; var version: String? }

/// The Scheduled tab's Triggers segment: script triggers waiting for the user's approval
/// first, then the triggers checks can wait on, each with the checks waiting on it. Each row
/// opens its card (`TriggerRoute`, pushed on the tab's navigation path).
struct TriggersSection: View {
    let model: AppModel

    var body: some View {
        if !model.supports(.triggers) {
            Text(model.knowsFeatures ? "The ymux on your Mac is too old to show triggers. Update it to approve them here."
                                     : "Triggers appear here once ymux on your Mac is reachable.").foregroundStyle(.secondary)
        } else if let listing = model.triggers {
            let pending = listing.triggers.filter { $0.pending != nil }
            if !pending.isEmpty {
                Section("Waiting for your approval") {
                    ForEach(pending) { trigger in
                        NavigationLink(value: TriggerRoute(id: trigger.id, version: trigger.pending?.version)) { pendingRow(trigger, trigger.pending!) }
                            .accessibilityIdentifier("pendingTrigger-" + trigger.id)
                    }
                }
            }
            Section {
                ForEach(listing.triggers.filter { $0.approved != nil }) { trigger in
                    NavigationLink(value: TriggerRoute(id: trigger.id, version: nil)) { row(trigger) }.accessibilityIdentifier("trigger-" + trigger.id)
                }
            } header: { Text("Triggers") } footer: {
                Text("ymux polls a trigger for a goal's check and wakes its lead only when it changes. Lead agents propose script triggers; one runs only after you approve that exact version, on your Mac.")
            }
            let closed = listing.triggers.filter(\.isClosed)
            if !closed.isEmpty {
                Section("Rejected and revoked") {
                    ForEach(closed) { trigger in
                        NavigationLink(value: TriggerRoute(id: trigger.id, version: nil)) { row(trigger) }
                    }
                }
            }
        } else {
            Text("Reading your Mac's triggers…").foregroundStyle(.secondary)
        }
    }

    private func pendingRow(_ trigger: HostAPI.Trigger, _ version: HostAPI.TriggerVersion) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "bolt.badge.clock").foregroundStyle(.orange)
                Text(trigger.id).font(.headline.monospaced()).foregroundStyle(.primary)
                Text("v" + version.shortVersion).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Text(version.title).font(.subheadline).foregroundStyle(.primary).lineLimit(2)
            Text((trigger.approved == nil ? "New trigger" : "Replaces v" + trigger.approved!.shortVersion) + (version.proposedByGoalTitle.map { " · from " + $0 } ?? ""))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }.padding(.vertical, 2)
    }

    private func row(_ trigger: HostAPI.Trigger) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: trigger.builtin ? "bolt.fill" : "bolt").foregroundStyle(trigger.isClosed ? Color.secondary : Color.accentColor)
                Text(trigger.id).font(.subheadline.monospaced().weight(.semibold)).foregroundStyle(.primary)
                Spacer(minLength: 4)
                Text(TriggerText.status(trigger)).font(.caption).foregroundStyle(trigger.isClosed ? .red : .secondary)
            }
            if let current = trigger.current { Text(current.title).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            ForEach(trigger.waits) { wait in
                Text("• " + wait.goalTitle + ": " + TriggerText.wait(wait)).font(.caption).foregroundStyle(TriggerText.isProblem(wait) ? .red : .secondary).lineLimit(2)
            }
        }.padding(.vertical, 2)
    }
}

enum TriggerText {
    static func status(_ trigger: HostAPI.Trigger) -> String {
        if trigger.builtin { return "built in" }
        if let approved = trigger.approved { return "v" + approved.shortVersion + (trigger.pending != nil ? " · change waiting" : "") }
        return trigger.versions.last.map { $0.status + " v" + $0.shortVersion } ?? ""
    }
    static func wait(_ wait: HostAPI.TriggerWait) -> String {
        func time(_ date: Date) -> String {
            date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
        }
        if let queuedAt = wait.wakeQueuedAt { return "Changed at " + time(queuedAt) + " · not delivered yet" }
        let last = wait.lastPollAt.map { "last poll " + time($0) } ?? "not polled yet"
        switch wait.status {
        case "unchanged": return "unchanged · " + last
        case "changed_settling": return "changed, settling · " + last
        case "changed_update_queued": return "changed, update queued · " + last
        case "error": return "error · " + last
        case "waiting_for_approval": return "waiting for your approval"
        case "rejected": return "rejected; doesn't run"
        case "revoked": return "revoked; doesn't run"
        case "args_invalid": return "args don't fit; doesn't run"
        default: return last
        }
    }
    static func isProblem(_ wait: HostAPI.TriggerWait) -> Bool { ["error", "rejected", "revoked", "args_invalid", "unknown_trigger"].contains(wait.status) }
}

/// A trigger version's card: what it runs and, for a pending version, what changed against
/// the approved one, with Approve, Reject (with a reason) and Run once. An approved version
/// can be revoked here too. Every decision names this exact version.
struct TriggerApprovalView: View {
    let model: AppModel
    let route: TriggerRoute
    let openGoal: (String) -> Void
    let done: () -> Void
    @State private var showChanges = true
    @State private var rejecting = false
    @State private var revoking = false
    @State private var reason = ""
    @State private var error: String?
    @State private var working = false
    @State private var running = false

    var body: some View {
        Group {
            if let (trigger, version) = model.triggers?.version(id: route.id, version: route.version) { card(trigger, version) }
            else if model.triggers == nil { ProgressView() }
            else { ContentUnavailableView("Not on your Mac any more", systemImage: "bolt.slash", description: Text(route.version.map { "Version \($0.prefix(8)) of \(route.id) isn't listed. It may have been decided or replaced." } ?? "\(route.id) isn't listed.")) }
        }
        .navigationTitle(route.id)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .task { await model.loadTriggers() }
    }

    private func card(_ trigger: HostAPI.Trigger, _ version: HostAPI.TriggerVersion) -> some View {
        let base = version.status == "pending" ? trigger.base(for: version) : nil
        return List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("v" + version.shortVersion).font(.subheadline.monospaced())
                        Text(label(version, base: base)).font(.caption.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill((version.status == "pending" ? Color.orange : Color.secondary).opacity(0.18)))
                    }
                    Text(version.title).font(.headline)
                    Text(version.description).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    if let goalID = version.proposedByGoalID {
                        Button("Proposed by the lead of " + (version.proposedByGoalTitle ?? "a goal")) { openGoal(goalID) }
                            .font(.caption).buttonStyle(.borderless).accessibilityIdentifier("triggerProposer")
                    }
                    if let reason = version.reason, ["rejected", "revoked"].contains(version.status) { Text("Reason: " + reason).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Section("Runs") {
                Text(version.settingsSummary).font(.caption.monospaced())
                if !version.isBuiltin { Text(version.shebang).font(.caption.monospaced()) }
                if let env = version.env {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Host environment passed to the script").font(.caption.weight(.semibold))
                        Text(env.joined(separator: ", ")).font(.subheadline.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !trigger.waits.isEmpty {
                    ForEach(trigger.waits) { wait in
                        NavigationLink(value: wait.goalID) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(wait.goalTitle + ": " + wait.condition).font(.caption).foregroundStyle(.primary).lineLimit(2)
                                if !wait.argsSummary.isEmpty { Text(wait.argsSummary).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2) }
                                Text(TriggerText.wait(wait)).font(.caption2).foregroundStyle(TriggerText.isProblem(wait) ? .red : .secondary)
                            }
                        }
                    }
                }
            }
            if !version.params.isEmpty {
                Section("Params") {
                    ForEach(version.params, id: \.name) { p in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.summary).font(.caption.monospaced())
                            if !p.description.isEmpty { Text(p.description).font(.caption2).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            if !version.isBuiltin {
                Section {
                    if base != nil {
                        Picker("Show", selection: $showChanges) { Text("Changes").tag(true); Text("Script").tag(false) }.pickerStyle(.segmented)
                    }
                    if let base, showChanges { CodeLines(lines: HostAPI.diff(from: base.reviewLines, to: version.reviewLines), numbered: false) }
                    else { CodeLines(lines: (version.script ?? "").split(separator: "\n", omittingEmptySubsequences: false).map { HostAPI.DiffLine(.kept, String($0)) }, numbered: true) }
                } header: { Text(base != nil && showChanges ? "Changes from v" + base!.shortVersion : "Script") }
            }
            if let error { Section { Text(error).font(.callout).foregroundStyle(.red) } }
            if !version.isBuiltin { actions(trigger, version) }
        }
        .alert("Reject \(trigger.id) v\(version.shortVersion)?", isPresented: $rejecting) {
            TextField("Reason (optional)", text: $reason).accessibilityIdentifier("rejectReason")
            Button("Reject", role: .destructive) { decide(trigger, version, "reject") }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The lead agent gets your reason and can propose a changed version.") }
        .alert("Revoke \(trigger.id) v\(version.shortVersion)?", isPresented: $revoking) {
            TextField("Reason (optional)", text: $reason)
            Button("Revoke", role: .destructive) { decide(trigger, version, "revoke") }
            Button("Cancel", role: .cancel) {}
        } message: { Text("ymux stops running it at once, and the waiting checks' leads get your reason.") }
        .sheet(isPresented: $running) { TriggerRunView(model: model, trigger: trigger, version: version) }
    }

    @ViewBuilder private func actions(_ trigger: HostAPI.Trigger, _ version: HostAPI.TriggerVersion) -> some View {
        Section {
            if version.status == "pending" {
                Button("Approve") { decide(trigger, version, "approve") }.disabled(working).accessibilityIdentifier("approveTrigger")
                Button("Reject…", role: .destructive) { reason = ""; rejecting = true }.disabled(working).accessibilityIdentifier("rejectTrigger")
            }
            if version.status == "pending" || version.status == "approved" {
                Button("Run once…") { running = true }.accessibilityIdentifier("runTriggerOnce")
            }
            if version.status == "approved" {
                Button("Revoke…", role: .destructive) { reason = ""; revoking = true }.disabled(working)
            }
            if working { ProgressView() }
        } footer: {
            if version.status == "pending" { Text("Approving lets ymux run exactly this version, on your Mac with your user's access, for every goal's checks that wait on \(trigger.id).") }
        }
    }

    private func label(_ version: HostAPI.TriggerVersion, base: HostAPI.TriggerVersion?) -> String {
        switch version.status {
        case "pending": return base == nil ? "New trigger" : "Replaces v" + base!.shortVersion
        case "builtin": return "Built in"
        default: return version.status.capitalized
        }
    }

    private func decide(_ trigger: HostAPI.Trigger, _ version: HostAPI.TriggerVersion, _ decision: String) {
        working = true; error = nil
        let text = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            if let failure = await model.decideTrigger(id: trigger.id, version: version.version, decision: decision, reason: text.isEmpty ? nil : text) { error = failure }
            else { done() }
            working = false
        }
    }
}

/// Lines of code or of a diff, monospaced, scrolling sideways.
struct CodeLines: View {
    let lines: [HostAPI.DiffLine]
    let numbered: Bool
    var body: some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { n, line in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(numbered ? String(n + 1) : line.kind.rawValue).foregroundStyle(.secondary).frame(width: numbered ? 24 : 10, alignment: .trailing)
                        Text(line.text.isEmpty ? " " : line.text).fixedSize()
                    }
                    .font(.system(size: 11, design: .monospaced)).padding(.vertical, 0.5).padding(.horizontal, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(line.kind == .added ? Color.green.opacity(0.18) : line.kind == .removed ? Color.red.opacity(0.18) : .clear)
                }
            }.textSelection(.enabled)
        }
        .accessibilityIdentifier(numbered ? "triggerScript" : "triggerDiff")
    }
}

/// Run once from the phone: with a waiting check's args or typed ones; shows what it printed.
struct TriggerRunView: View {
    let model: AppModel
    let trigger: HostAPI.Trigger
    let version: HostAPI.TriggerVersion
    @Environment(\.dismiss) private var dismiss
    @State private var source = ""
    @State private var values: [String: String] = [:]
    @State private var flags: [String: Bool] = [:]
    @State private var result: HostAPI.TriggerRunResult?
    @State private var error: String?
    @State private var running = false

    var body: some View {
        NavigationStack {
            Form {
                Section { Text("It runs now on your Mac and shows what it prints. Nothing is approved, no baseline moves and no lead agent is woken.").font(.caption).foregroundStyle(.secondary) }
                if !trigger.waits.isEmpty {
                    Picker("Use args from", selection: $source) {
                        Text("What I type").tag("")
                        ForEach(trigger.waits) { Text($0.goalTitle + ": " + $0.condition).tag($0.id) }
                    }
                }
                if source.isEmpty && !version.params.isEmpty {
                    Section("Args") {
                        ForEach(version.params, id: \.name) { p in
                            if p.type == "boolean" { Toggle(p.name, isOn: Binding(get: { flags[p.name] ?? (p.defaultText == "true") }, set: { flags[p.name] = $0 })) }
                            else { TextField(p.name + (p.type == "string_list" ? " (comma-separated)" : ""), text: Binding(get: { values[p.name] ?? "" }, set: { values[p.name] = $0 }),
                                             prompt: Text(p.defaultText.map { "default " + $0 } ?? (p.required ? p.name + " (required)" : p.name))).textInputAutocapitalization(.never).autocorrectionDisabled() }
                        }
                    }
                }
                Section {
                    Button(running ? "Running…" : "Run") { run() }.disabled(running).accessibilityIdentifier("runTriggerNow")
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
                if let result {
                    Section((result.error == nil ? "Printed \(result.lines.count) line\(result.lines.count == 1 ? "" : "s")" : "Failed") + String(format: " in %.1f s", result.seconds)) {
                        if let failure = result.error { Text(failure).font(.caption.monospaced()).foregroundStyle(.red) }
                        if !result.lines.isEmpty { CodeLines(lines: result.lines.map { HostAPI.DiffLine(.kept, $0) }, numbered: true) }
                    }
                }
            }
            .navigationTitle("Run \(trigger.id) once").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func run() {
        running = true; error = nil
        // Put the keyboard away, so what it printed shows.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        var request = HostAPI.TriggerRunOnce(id: trigger.id, version: version.version)
        if let wait = trigger.waits.first(where: { $0.id == source }) { request.goalID = wait.goalID; request.checkID = wait.checkID }
        else {
            var args: [String: HostAPI.JSONValue] = [:]
            for p in version.params {
                if p.type == "boolean" { if let flag = flags[p.name] { args[p.name] = .bool(flag) }; continue }
                let text = (values[p.name] ?? "").trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }
                switch p.type {
                case "integer": args[p.name] = Int(text).map { .number(Double($0)) } ?? .string(text)
                case "string_list": args[p.name] = .array(text.split(separator: ",").map { .string($0.trimmingCharacters(in: .whitespaces)) })
                default: args[p.name] = .string(text)
                }
            }
            request.args = args
        }
        Task {
            switch await model.runTriggerOnce(request) {
            case .success(let r): result = r
            case .failure(let f): error = f.message
            }
            running = false
        }
    }
}
