import SwiftUI
import YmuxCore
import YmuxProtocol

extension Notification.Name {
    /// A `ymux://trigger?id=…&version=…` link: opens the Triggers tab at that trigger's card.
    static let openTrigger = Notification.Name("ymuxOpenTrigger")
}

/// Routes trigger links from a goal's human actions and discussion to the Triggers tab of
/// the Scheduled goals page, on whichever host has the trigger.
@MainActor enum TriggerLinks {
    /// Handles a trigger link; false for any other URL.
    static func open(_ url: URL) -> Bool {
        guard let link = LedgerMarkdown.triggerLink(url) else { return false }
        show(link.id, version: link.version)
        return true
    }
    /// Opens the Triggers tab at a trigger, and at a version's card if it's still waiting.
    static func show(_ id: String, version: String? = nil) {
        TriggerFocus.shared.request = .init(id: id, version: version)
        NotificationCenter.default.post(name: .openTrigger, object: id)
    }
}

/// The trigger the Triggers tab should show next: set by a link, taken by the tab.
@MainActor final class TriggerFocus: ObservableObject {
    static let shared = TriggerFocus()
    struct Request: Equatable { var id: String; var version: String?; var token = UUID() }
    @Published var request: Request?
}

/// The Triggers tab: script triggers waiting for the user's approval first, then the triggers
/// checks can wait on with the checks waiting on each, then rejected and revoked ones.
/// With remote hosts, a picker chooses whose triggers it shows; theirs come from the host API.
struct TriggersPane: View {
    @LiveModel var model: any WorkspaceHost
    @Environment(\.workspaceTheme) private var theme
    @ObservedObject private var remotes = RemoteHosts.shared
    @ObservedObject private var focus = TriggerFocus.shared
    @State private var hostID = "local"
    @State private var error: String?
    @State private var highlighted: String?
    @State private var showClosed = false

    private var host: any WorkspaceHost { remotes.hosts.first { $0.config.id == hostID } ?? model }

    var body: some View {
        let listing = host.triggerListing
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("A trigger is something ymux polls for a goal's check, so the lead agent wakes only when it changes. Pull requests and issues are built in. Lead agents can propose a script trigger for anything else; it runs only after you approve that exact version, on the selected host, with your user's access.")
                        .foregroundStyle(theme.secondaryTextColor).frame(maxWidth: 620, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    if !remotes.hosts.isEmpty {
                        Picker("Host", selection: $hostID) {
                            Text("This Mac").tag("local")
                            ForEach(remotes.hosts, id: \.config.id) { Text($0.config.name).tag($0.config.id) }
                        }.pickerStyle(.menu).frame(maxWidth: 260)
                    }
                    if let error { Text(error).font(.callout).foregroundStyle(theme.dangerColor).textSelection(.enabled) }
                    if let listing { sections(listing) }
                    else { Text(host === model ? "No triggers." : "Reading this host's triggers… (an older ymux there has none)").foregroundStyle(theme.secondaryTextColor) }
                }
                .padding(20).frame(maxWidth: 820, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { take(focus.request, proxy: proxy) }
            .onChange(of: focus.request) { _, request in take(request, proxy: proxy) }
        }
        .task(id: hostID) { await refresh() }
    }

    @ViewBuilder private func sections(_ listing: HostAPI.Triggers) -> some View {
        let pending = listing.triggers.filter { $0.pending != nil }
        let open = listing.triggers.filter { $0.approved != nil }
        let closed = listing.triggers.filter(\.isClosed)
        if !pending.isEmpty {
            Text("Waiting for your approval").font(.title3.weight(.semibold))
            ForEach(pending) { trigger in
                TriggerApprovalCard(trigger: trigger, version: trigger.pending!, host: host, highlighted: highlighted == trigger.id, onError: { error = $0 })
                    .id("trigger:" + trigger.id + ":pending")
            }
        }
        Text("Triggers").font(.title3.weight(.semibold)).padding(.top, pending.isEmpty ? 0 : 8)
        ForEach(open) { trigger in
            TriggerRow(trigger: trigger, host: host, highlighted: highlighted == trigger.id && trigger.pending == nil, onError: { error = $0 }).id("trigger:" + trigger.id)
        }
        if !closed.isEmpty {
            DisclosureGroup(isExpanded: $showClosed) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(closed) { trigger in TriggerRow(trigger: trigger, host: host, highlighted: highlighted == trigger.id, onError: { error = $0 }).id("trigger:" + trigger.id) }
                }.padding(.top, 6)
            } label: { Text("Rejected and revoked (\(closed.count))").foregroundStyle(theme.secondaryTextColor) }
        }
    }

    private func refresh() async {
        do { try await host.refreshTriggers(); error = nil } catch { self.error = error.localizedDescription }
    }

    /// Opens a linked trigger: on the host that has it, scrolled to and outlined.
    private func take(_ request: TriggerFocus.Request?, proxy: ScrollViewProxy) {
        guard let request else { return }
        focus.request = nil
        let hosts: [any WorkspaceHost] = [model] + remotes.hosts
        if let owner = hosts.first(where: { $0.triggerListing?.triggers.contains { $0.id == request.id } == true }) {
            hostID = (owner as? RemoteHost)?.config.id ?? "local"
        }
        highlighted = request.id
        let listing = host.triggerListing
        let isPending = listing?.triggers.first { $0.id == request.id }?.pending.map { request.version == nil || $0.version == request.version } ?? false
        if let version = request.version, listing?.version(id: request.id, version: version) == nil {
            error = "Version \(version.prefix(8)) of \(request.id) isn't on this host any more."
        }
        DispatchQueue.main.async { withAnimation { proxy.scrollTo("trigger:" + request.id + (isPending ? ":pending" : ""), anchor: .top) } }
    }
}

private struct TriggerEnvironment: View {
    let names: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Host environment passed to the script").font(.caption.weight(.semibold))
            Text(names.joined(separator: ", ")).font(.body.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A pending version: what it runs, what changed since the approved version, and the decision.
struct TriggerApprovalCard: View {
    let trigger: HostAPI.Trigger
    let version: HostAPI.TriggerVersion
    let host: any WorkspaceHost
    var highlighted = false
    let onError: (String?) -> Void
    @Environment(\.workspaceTheme) private var theme
    @State private var showChanges = true
    @State private var rejecting = false
    @State private var reason = ""
    @State private var running = false
    @State private var working = false

    var body: some View {
        let base = trigger.base(for: version)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "bolt.badge.clock").foregroundStyle(theme.attentionColor)
                Text(trigger.id).font(.headline.monospaced())
                Text("v" + version.shortVersion).font(.callout.monospaced()).foregroundStyle(theme.secondaryTextColor)
                Text(base == nil ? "New trigger" : "Replaces v" + base!.shortVersion).font(.caption.weight(.medium))
                    .padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(theme.attentionColor.opacity(0.15)))
                Spacer()
            }
            Text(version.title).font(.body.weight(.semibold))
            Text(version.description).foregroundStyle(theme.secondaryTextColor).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            proposer
            Text(version.settingsSummary + " · " + version.shebang).font(.caption.monospaced()).foregroundStyle(theme.secondaryTextColor)
            if let env = version.env { TriggerEnvironment(names: env) }
            if !version.params.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Params").font(.caption.weight(.semibold))
                    ForEach(version.params, id: \.name) { p in
                        Text(p.summary + (p.description.isEmpty ? "" : " — " + p.description)).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
            if base != nil {
                Picker("", selection: $showChanges) { Text("Changes").tag(true); Text("Script").tag(false) }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 220)
            }
            if let base, showChanges { TriggerDiffView(lines: HostAPI.diff(from: base.reviewLines, to: version.reviewLines)) }
            else { TriggerScriptView(script: version.script ?? "") }
            if !trigger.waits.isEmpty {
                Text(trigger.waits.count == 1 ? "1 check waits on this trigger" : "\(trigger.waits.count) checks wait on this trigger").font(.caption).foregroundStyle(theme.secondaryTextColor)
            }
            HStack(spacing: 8) {
                Button("Approve") { decide("approve", nil) }.buttonStyle(.borderedProminent).disabled(working)
                    .help("Let ymux run exactly this version for every goal's checks that wait on \(trigger.id)")
                Button("Reject…") { rejecting = true }.disabled(working)
                    .popover(isPresented: $rejecting, arrowEdge: .bottom) { rejectForm }
                Button("Run once…") { running = true }.help("Run this version now and see what it prints, without approving it")
                if working { ProgressView().controlSize(.small) }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.attentionColor.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(highlighted ? theme.focusColor : theme.attentionColor.opacity(0.5), lineWidth: highlighted ? 2 : 1))
        .sheet(isPresented: $running) { TriggerRunSheet(trigger: trigger, version: version, host: host) }
    }

    @ViewBuilder private var proposer: some View {
        HStack(spacing: 4) {
            Text("Proposed" + (version.proposedAt.map { " " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "")).foregroundStyle(theme.secondaryTextColor)
            if let goalID = version.proposedByGoalID {
                Text("by the lead of").foregroundStyle(theme.secondaryTextColor)
                Button(version.proposedByGoalTitle ?? "a goal") { NotificationCenter.default.post(name: .openGoalOnAnyHost, object: goalID) }.buttonStyle(.link)
            }
        }.font(.caption)
    }

    private var rejectForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Reject \(trigger.id) v\(version.shortVersion)").font(.headline)
            Text("The lead agent gets your reason and can propose a changed version.").font(.caption).foregroundStyle(.secondary)
            TextField("Reason (optional)", text: $reason, axis: .vertical).lineLimit(3...6).frame(width: 340)
            HStack { Spacer(); Button("Cancel") { rejecting = false }; Button("Reject", role: .destructive) { rejecting = false; decide("reject", reason) }.keyboardShortcut(.defaultAction) }
        }.padding(14)
    }

    private func decide(_ decision: String, _ reason: String?) {
        working = true
        let host = host, id = trigger.id, version = version.version
        Task { @MainActor in
            do { try await host.decideTrigger(id: id, version: version, decision: decision, reason: reason?.isEmpty == true ? nil : reason); onError(nil) }
            catch { onError(error.localizedDescription) }
            working = false
        }
    }
}

/// A trigger checks can wait on, with each waiting check, its state and Poll now.
struct TriggerRow: View {
    let trigger: HostAPI.Trigger
    let host: any WorkspaceHost
    var highlighted = false
    let onError: (String?) -> Void
    @Environment(\.workspaceTheme) private var theme
    @State private var revoking = false
    @State private var deleting = false
    @State private var reason = ""
    @State private var running = false
    @State private var showScript = false

    var body: some View {
        let current = trigger.current
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: trigger.builtin ? "bolt.fill" : "bolt").foregroundStyle(trigger.isClosed ? theme.secondaryTextColor : theme.accentColor)
                Text(trigger.id).font(.headline.monospaced())
                Text(statusText).font(.caption).foregroundStyle(trigger.isClosed ? theme.dangerColor : theme.secondaryTextColor)
                Spacer()
                if !trigger.builtin, let approved = trigger.approved {
                    Button("Run once…") { running = true }.controlSize(.small)
                        .sheet(isPresented: $running) { TriggerRunSheet(trigger: trigger, version: approved, host: host) }
                    Button("Revoke…") { revoking = true }.controlSize(.small)
                        .popover(isPresented: $revoking, arrowEdge: .bottom) { revokeForm(approved) }
                }
                if !trigger.builtin, trigger.waits.isEmpty, let last = trigger.versions.last {
                    Button("Delete") { deleting = true }.controlSize(.small)
                        .confirmationDialog("Delete \(trigger.id)?", isPresented: $deleting) {
                            Button("Delete Trigger", role: .destructive) { decide("delete", last.version, nil) }
                        } message: { Text("Its versions and your decisions are kept in ymux's data, but it's no longer listed and checks can't use it.") }
                }
            }
            if let current {
                Text(current.title).fontWeight(.medium)
                Text(current.description).font(.callout).foregroundStyle(theme.secondaryTextColor).lineLimit(3).textSelection(.enabled)
                Text(current.settingsSummary + (current.params.isEmpty ? "" : " · params: " + current.params.map(\.name).joined(separator: ", "))).font(.caption.monospaced()).foregroundStyle(theme.secondaryTextColor)
                if let env = current.env { TriggerEnvironment(names: env) }
                if let reason = current.reason, trigger.isClosed { Text("Reason: " + reason).font(.caption).foregroundStyle(theme.secondaryTextColor) }
                if !trigger.builtin {
                    DisclosureGroup(isExpanded: $showScript) { TriggerScriptView(script: current.script ?? "") } label: { Text("Script · " + current.shebang).font(.caption) }
                }
            }
            if trigger.waits.isEmpty {
                Text("No check waits on it.").font(.caption).foregroundStyle(theme.secondaryTextColor)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(trigger.waits) { wait in TriggerWaitRow(wait: wait, host: host) }
                }.padding(.leading, 22)
            }
        }
        .padding(12)
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(highlighted ? theme.focusColor : theme.borderColor, lineWidth: highlighted ? 2 : 1))
    }

    private var statusText: String {
        if trigger.builtin { return "built in" }
        if let approved = trigger.approved { return "approved v" + approved.shortVersion + (trigger.pending != nil ? " · change waiting for approval" : "") }
        if let last = trigger.versions.last { return last.status + " v" + last.shortVersion }
        return ""
    }

    private func revokeForm(_ approved: HostAPI.TriggerVersion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Revoke \(trigger.id) v\(approved.shortVersion)").font(.headline)
            Text("ymux stops running it at once. The leads of the \(trigger.waits.count) waiting check\(trigger.waits.count == 1 ? "" : "s") get your reason.").font(.caption).foregroundStyle(.secondary)
            TextField("Reason (optional)", text: $reason, axis: .vertical).lineLimit(3...6).frame(width: 340)
            HStack { Spacer(); Button("Cancel") { revoking = false }; Button("Revoke", role: .destructive) { revoking = false; decide("revoke", approved.version, reason) }.keyboardShortcut(.defaultAction) }
        }.padding(14)
    }

    private func decide(_ decision: String, _ version: String, _ reason: String?) {
        let host = host, id = trigger.id
        Task { @MainActor in
            do { try await host.decideTrigger(id: id, version: version, decision: decision, reason: reason?.isEmpty == true ? nil : reason); onError(nil) }
            catch { onError(error.localizedDescription) }
        }
    }
}

/// A check waiting on a trigger: its goal, condition and args, how its polls go, and Poll now.
struct TriggerWaitRow: View {
    let wait: HostAPI.TriggerWait
    let host: any WorkspaceHost
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Button(wait.goalTitle) { NotificationCenter.default.post(name: .openGoalOnAnyHost, object: wait.goalID) }.buttonStyle(.link).lineLimit(1)
                    Text("· " + wait.condition).lineLimit(2)
                }.font(.callout)
                if !wait.argsSummary.isEmpty { Text(wait.argsSummary).font(.caption.monospaced()).foregroundStyle(theme.secondaryTextColor).lineLimit(2).textSelection(.enabled) }
                HStack(spacing: 4) {
                    Text(Self.statusText(wait)).foregroundStyle(color)
                    if wait.running { ProgressView().controlSize(.mini) }
                }.font(.caption)
                if let error = wait.lastError { Text(error).font(.caption).foregroundStyle(theme.dangerColor).lineLimit(3).textSelection(.enabled) }
            }
            Spacer()
            if wait.approval == "approved" {
                Button("Poll now") { host.pollPullRequestWatchNow(goalID: wait.goalID, checkID: wait.checkID) }.controlSize(.small)
                    .disabled(wait.running && wait.wakeQueuedAt == nil)
                    .help("Poll for changes now and retry delivery of any queued watch update")
            }
        }
    }
    private var color: Color {
        switch wait.status {
        case "error", "rejected", "revoked", "args_invalid", "unknown_trigger": return theme.dangerColor
        case "changed_settling", "changed_update_queued", "waiting_for_approval": return theme.attentionColor
        default: return theme.secondaryTextColor
        }
    }
    static func statusText(_ wait: HostAPI.TriggerWait) -> String {
        if let queuedAt = wait.wakeQueuedAt { return watchWakeStatus(queuedAt) }
        let last = wait.lastPollAt.map { "last poll " + $0.formatted(date: Calendar.current.isDateInToday($0) ? .omitted : .abbreviated, time: .shortened) } ?? "not polled yet"
        switch wait.status {
        case "waiting_for_first_poll": return last
        case "unchanged": return "Unchanged · " + last
        case "changed_settling": return "Changed · waiting for it to settle · " + last
        case "changed_update_queued": return "Changed · update queued · " + last
        case "error": return "Error · " + last
        case "waiting_for_approval": return "Waiting for your approval; it doesn't run yet"
        case "rejected": return "You rejected this trigger; it doesn't run"
        case "revoked": return "You revoked this trigger; it doesn't run"
        case "args_invalid": return "Its args don't fit the approved version; it doesn't run"
        default: return wait.status
        }
    }
}

/// A script, numbered, scrolling inside the card.
struct TriggerScriptView: View {
    let script: String
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        TriggerCodeBox(lines: script.split(separator: "\n", omittingEmptySubsequences: false).map { HostAPI.DiffLine(.kept, String($0)) }, numbered: true)
    }
}

/// The lines that changed against the version a pending one replaces, with context.
struct TriggerDiffView: View {
    let lines: [HostAPI.DiffLine]
    var body: some View { TriggerCodeBox(lines: lines, numbered: false) }
}

struct TriggerCodeBox: View {
    let lines: [HostAPI.DiffLine]
    let numbered: Bool
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { n, line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(numbered ? String(n + 1) : line.kind.rawValue).foregroundStyle(theme.secondaryTextColor).frame(width: numbered ? 28 : 10, alignment: .trailing)
                        Text(line.text.isEmpty ? " " : line.text)
                    }
                    .font(.system(size: 11.5, design: .monospaced)).padding(.horizontal, 6).padding(.vertical, 0.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(line.kind == .added ? theme.successColor.opacity(0.15) : line.kind == .removed ? theme.dangerColor.opacity(0.15) : .clear)
                }
            }.textSelection(.enabled).padding(.vertical, 4)
        }
        .frame(maxHeight: 340)
        .background(RoundedRectangle(cornerRadius: 6).fill(theme.surfaceColor))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor))
    }
}

/// Run once: with a waiting check's args or ones typed in; shows the lines or the failure.
struct TriggerRunSheet: View {
    let trigger: HostAPI.Trigger
    let version: HostAPI.TriggerVersion
    let host: any WorkspaceHost
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspaceTheme) private var theme
    @State private var source = ""
    @State private var values: [String: String] = [:]
    @State private var flags: [String: Bool] = [:]
    @State private var result: HostAPI.TriggerRunResult?
    @State private var error: String?
    @State private var running = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Run \(trigger.id) v\(version.shortVersion) once").font(.headline)
            Text("It runs now on this host, as it would for a check, and shows what it prints. Nothing is approved, no baseline moves and no lead agent is woken.")
                .font(.caption).foregroundStyle(theme.secondaryTextColor).fixedSize(horizontal: false, vertical: true)
            if !trigger.waits.isEmpty {
                Picker("Args", selection: $source) {
                    Text("Typed below").tag("")
                    ForEach(trigger.waits) { Text($0.goalTitle + " · " + $0.condition).tag($0.id) }
                }
            }
            if source.isEmpty {
                ForEach(version.params, id: \.name) { p in
                    if p.type == "boolean" {
                        Toggle(p.name, isOn: Binding(get: { flags[p.name] ?? (p.defaultText == "true") }, set: { flags[p.name] = $0 }))
                    } else if p.type == "enum", let options = p.values {
                        Picker(p.name, selection: Binding(get: { values[p.name] ?? p.defaultText ?? "" }, set: { values[p.name] = $0 })) {
                            if !p.required { Text("default").tag(p.defaultText ?? "") }
                            ForEach(options, id: \.self) { Text($0).tag($0) }
                        }
                    } else {
                        TextField(p.name + (p.type == "string_list" ? " (comma-separated)" : ""), text: Binding(get: { values[p.name] ?? "" }, set: { values[p.name] = $0 }),
                                  prompt: Text(p.defaultText.map { "default " + $0 } ?? (p.required ? "required" : "")))
                    }
                }
            }
            HStack {
                Button("Run") { run() }.keyboardShortcut(.defaultAction).disabled(running)
                if running { ProgressView().controlSize(.small); Text("Running… (at most \(version.timeoutSeconds) s)").font(.caption).foregroundStyle(theme.secondaryTextColor) }
                Spacer()
                Button("Close") { dismiss() }
            }
            if let error { Text(error).font(.callout).foregroundStyle(theme.dangerColor).textSelection(.enabled) }
            if let result {
                Text((result.error == nil ? "Printed \(result.lines.count) line\(result.lines.count == 1 ? "" : "s")" : "Failed") + String(format: " in %.1f s", result.seconds))
                    .font(.caption.weight(.semibold)).foregroundStyle(result.error == nil ? theme.successColor : theme.dangerColor)
                if let failure = result.error { Text(failure).font(.caption.monospaced()).foregroundStyle(theme.dangerColor).textSelection(.enabled) }
                if !result.lines.isEmpty { TriggerCodeBox(lines: result.lines.map { HostAPI.DiffLine(.kept, $0) }, numbered: true) }
            }
        }
        .padding(18).frame(width: 560)
    }

    private func run() {
        running = true; error = nil
        var request = HostAPI.TriggerRunOnce(id: trigger.id, version: version.version)
        if let wait = trigger.waits.first(where: { $0.id == source }) { request.goalID = wait.goalID; request.checkID = wait.checkID }
        else { request.args = Self.args(version.params, values: values, flags: flags) }
        let host = host
        Task { @MainActor in
            do { result = try await host.runTriggerOnce(request) } catch { self.error = error.localizedDescription }
            running = false
        }
    }

    /// What was typed, as the params' JSON values; an empty optional field is left to its default.
    static func args(_ params: [HostAPI.TriggerParam], values: [String: String], flags: [String: Bool]) -> [String: HostAPI.JSONValue] {
        var args: [String: HostAPI.JSONValue] = [:]
        for p in params {
            if p.type == "boolean" { if let flag = flags[p.name] { args[p.name] = .bool(flag) }; continue }
            let text = (values[p.name] ?? "").trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            switch p.type {
            case "integer": args[p.name] = Int(text).map { .number(Double($0)) } ?? .string(text)
            case "string_list": args[p.name] = .array(text.split(separator: ",").map { .string($0.trimmingCharacters(in: .whitespaces)) }.filter { $0 != .string("") })
            default: args[p.name] = .string(text)
            }
        }
        return args
    }
}
