import SwiftUI
import YmuxCore

/// Goals ymux creates on a schedule (#225): the list, and an editor for one at a time; and,
/// in its Triggers tab, what checks can wait on and the script triggers waiting for approval.
struct NextScheduledGoalsPage: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    @Environment(\.workspaceTheme) private var theme
    /// The schedule being edited, as edited so far; new when it isn't in the list yet.
    @State private var editing: ScheduledGoal?
    @State private var error: String?
    @State private var deleting: ScheduledGoal?
    @AppStorage("scheduledGoalsSegment") private var segment = "goals"
    @ObservedObject private var focus = TriggerFocus.shared
    @ObservedObject private var remotes = RemoteHosts.shared

    var body: some View {
        let pending = model.pendingTriggerCount + remotes.hosts.map(\.pendingTriggerCount).reduce(0, +)
        VStack(alignment: .leading, spacing: 0) {
            if segment == "triggers" { TriggersPane(model: model) } else { goals }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                WorkspaceTabPicker(title: "Schedule tabs", selection: $segment) {
                    Text("Scheduled goals").tag("goals")
                    Text(pending > 0 ? "Triggers (\(pending))" : "Triggers").tag("triggers")
                }
                .help(pending > 0 ? "\(pending) trigger\(pending == 1 ? "" : "s") waiting for your approval" : "Scheduled goals, and the triggers checks can wait on")
            }
        }
        .onAppear { if focus.request != nil { segment = "triggers" } }
        .onChange(of: focus.request) { _, request in if request != nil { segment = "triggers" } }
    }

    @ViewBuilder private var goals: some View {
        let items = model.view.scheduledGoals
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("A scheduled goal creates a new goal at the times you choose, with its title, description, project and model, as if you'd used New goal. {{timestamp}} in the title becomes the time of the run. ymux has to be running: a run missed while it was closed happens once when it opens. Run Now creates one right away without changing the schedule. Ask the goal manager to set one up, or add one here.")
                    .foregroundStyle(theme.secondaryTextColor).frame(maxWidth: 620, alignment: .leading)
                Button { error = nil; editing = Self.newSchedule() } label: { Label("New scheduled goal", systemImage: "plus") }
                    .disabled(editing.map { draft in !items.contains { $0.id == draft.id } } ?? false)
                if let draft = editing, !items.contains(where: { $0.id == draft.id }) { editor }
                ForEach(items) { item in
                    if editing?.id == item.id { editor } else { row(item) }
                }
                if items.isEmpty && editing == nil {
                    Text("No scheduled goals yet.").foregroundStyle(theme.secondaryTextColor)
                }
                if editing == nil, let error { Text(error).font(.callout).foregroundStyle(theme.dangerColor) }
            }
            .padding(20).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog("Delete this scheduled goal?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { item in
            Button("Delete Scheduled Goal", role: .destructive) {
                do { try model.deleteScheduledGoal(item.id, expectedRevision: item.revision); error = nil } catch { self.error = error.localizedDescription }
            }
        } message: { item in Text("“\(item.title)” won't create any more goals. Goals it already created stay.") }
    }

    static func newSchedule() -> ScheduledGoal {
        // Tomorrow at 9:00 is a common first choice and is always in the future.
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Date())) ?? Date()
        return ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow))
    }

    private func row(_ item: ScheduledGoal) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.title).font(.headline).lineLimit(2)
                Spacer()
                Toggle("On", isOn: Binding(get: { item.enabled }, set: { on in
                    var changed = item; changed.enabled = on
                    do { try model.saveScheduledGoal(changed, expectedRevision: item.revision); error = nil } catch { self.error = error.localizedDescription }
                })).toggleStyle(.switch).labelsHidden().controlSize(.small).help(item.enabled ? "Pause this schedule" : "Turn this schedule on")
            }
            Text(item.schedule.summary() + " · " + nextText(item)).foregroundStyle(theme.secondaryTextColor)
            Text(([projectText(item.projectIDs)] + [modelText(item.modelChoice)] + (item.background == true ? ["in the background"] : [])).joined(separator: " · ")).font(.callout).foregroundStyle(theme.secondaryTextColor)
            if let last = item.lastRun {
                HStack(spacing: 4) {
                    Text("Last run " + GoalRepeat.format(last, "EEE d MMM HH:mm") + (item.lastGoalID == nil ? "" : ":"))
                    if let id = item.lastGoalID {
                        if let goal = workspaceView.state.goals?.first(where: { $0.id == id }) {
                            Button(goal.title) { model.ui.openGoalDiscussion(id) }.buttonStyle(.link).lineLimit(1)
                        } else { Text("the goal it created was deleted") }
                    }
                }.font(.callout).foregroundStyle(theme.secondaryTextColor)
            }
            if let failure = item.lastError { Text(failure).font(.callout).foregroundStyle(theme.dangerColor) }
            HStack(spacing: 10) {
                Button("Run Now") { runNow(item) }.help("Create this goal now. The schedule's next run doesn't change.")
                Button("Edit") { error = nil; editing = item }
                Button("Delete…", role: .destructive) { deleting = item }
            }.controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(theme.surfaceColor))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.borderColor))
    }

    /// Creates the schedule's goal now (#227); the row's last run then links to it.
    private func runNow(_ item: ScheduledGoal) {
        do { try model.runScheduledGoalNow(item.id); error = nil } catch { self.error = "Couldn't run “\(item.title)”: " + error.localizedDescription }
    }

    private func nextText(_ item: ScheduledGoal) -> String {
        if let next = item.nextRun { return "next " + GoalRepeat.format(next, "EEE d MMM HH:mm") }
        return item.enabled ? "no next run" : item.schedule.kind == .once && item.lastRun != nil ? "done" : "paused"
    }
    private func projectText(_ ids: [String]) -> String {
        guard let first = ids.first else { return "Any project (the lead chooses)" }
        return workspaceView.goalProjectName(first) + (ids.count > 1 ? " +\(ids.count - 1)" : "")
    }
    private func modelText(_ choice: ModelChoice?) -> String {
        choice.map { $0.model + " · " + ($0.effort.isEmpty ? "default" : $0.effort) } ?? model.view.defaultModelChoice.map { "Default model (\($0.shortLabel))" } ?? "Default model"
    }

    @ViewBuilder private var editor: some View {
        if let draft = editing {
            ScheduledGoalEditor(model: model, draft: draft, error: error, save: { item in
                let existing = model.view.scheduledGoals.first { $0.id == item.id }
                do { try model.saveScheduledGoal(item, expectedRevision: existing?.revision); editing = nil; error = nil }
                catch { self.error = error.localizedDescription }
            }, cancel: { editing = nil; error = nil })
            .id(draft.id)
        }
    }
}

/// The form for one scheduled goal; Save hands the edited copy back.
struct ScheduledGoalEditor: View {
    @ObservedHost var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    @Environment(\.workspaceTheme) private var theme
    @State var draft: ScheduledGoal
    let error: String?
    let save: (ScheduledGoal) -> Void
    let cancel: () -> Void
    @State private var choosingProject = false
    @FocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Goal title, for example “Triage new issues {{timestamp}}”", text: $draft.title)
                .textFieldStyle(.roundedBorder).font(.body.weight(.semibold)).focused($titleFocused)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $draft.detail).font(.body).scrollContentBackground(.hidden).frame(height: 140)
                if draft.detail.isEmpty {
                    Text("Description: what to do, context, and how the lead knows it's done.").foregroundStyle(.tertiary).padding(.leading, 5).allowsHitTesting(false)
                }
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 6).fill(theme.backgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor))
            // Side by side when they fit; one above the other in a narrow column (#226).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { projectChip; modelMenu; Spacer() }
                VStack(alignment: .leading, spacing: 8) { projectChip; modelMenu }
            }
            .font(.callout)
            // One control per row, so the form fits a narrow window.
            Picker("Repeat", selection: kind) { ForEach(GoalRepeat.Kind.allCases) { Text($0.label).tag($0) } }.fixedSize()
            DatePicker(draft.schedule.kind == .once ? "At" : "Starting", selection: start, displayedComponents: [.date, .hourAndMinute]).fixedSize()
            if draft.schedule.kind == .weekly {
                HStack(spacing: 4) {
                    Text("On")
                    ForEach(1...7, id: \.self) { day in
                        let on = draft.schedule.weekdays?.contains(day) == true
                        Button {
                            var days = Set(draft.schedule.weekdays ?? [])
                            if on { days.remove(day) } else { days.insert(day) }
                            draft.schedule.weekdays = days.sorted()
                        } label: {
                            Text(Calendar.current.shortStandaloneWeekdaySymbols[day % 7]).frame(minWidth: 26).padding(.vertical, 3).padding(.horizontal, 3)
                                // Chosen days look like the sidebar's selected row.
                                .foregroundStyle(on ? theme.textColor : theme.secondaryTextColor)
                                .background(RoundedRectangle(cornerRadius: 5).fill(on ? theme.selectionColor : Color.clear))
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(on ? Color.clear : theme.borderColor))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
            if draft.schedule.kind == .interval {
                HStack(spacing: 6) {
                    Text("Every")
                    TextField("Minutes", value: Binding(get: { draft.schedule.everyMinutes ?? 60 }, set: { draft.schedule.everyMinutes = $0 }), format: .number)
                        .textFieldStyle(.roundedBorder).frame(width: 70)
                    Text("minutes (at least \(GoalRepeat.minimumMinutes))")
                }
            }
            Toggle("On", isOn: $draft.enabled)
            // #279: runs you don't need to see or close yourself.
            Toggle("Run in the background", isOn: Binding(get: { draft.background == true }, set: { draft.background = $0 ? true : nil }))
                .help("Each run's goal waits in the sidebar's Background section unless it's working or needs you, and its lead closes it when there's nothing for you. A run is skipped while the previous one's goal is open.")
            Text(draft.schedule.summary()).font(.callout).foregroundStyle(theme.secondaryTextColor)
            if let error { Text(error).font(.callout).foregroundStyle(theme.dangerColor) }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Save") { save(draft) }.buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(theme.surfaceColor))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.focusColor.opacity(0.6)))
        .onAppear { if draft.title.isEmpty { titleFocused = true } }
    }

    private var projectChip: some View {
        Button { choosingProject = true } label: {
            Label(draft.projectIDs.first.map { workspaceView.goalProjectName($0) + (draft.projectIDs.count > 1 ? " +\(draft.projectIDs.count - 1)" : "") } ?? "Any project", systemImage: "folder")
        }
        .buttonStyle(.plain).foregroundStyle(theme.secondaryTextColor).fixedSize().help("Choose the goal's project; type to filter")
        .popover(isPresented: $choosingProject, arrowEdge: .bottom) {
            ProjectPicker(targets: workspaceView.projectTargets(), archivedTargets: workspaceView.projectTargets(archived: true), current: draft.projectIDs.first ?? "", choose: { id in
                // Other projects an agent set stay, after the new primary one.
                draft.projectIDs = id.isEmpty ? [] : [id] + draft.projectIDs.dropFirst().filter { $0 != id }
                choosingProject = false
            }, noneTitle: "Let the lead agent choose")
        }
    }
    private var modelMenu: some View {
        let available = model.view.availableModelChoices
        return Menu {
            Button(model.view.defaultModelChoice.map { "App default (\($0.shortLabel))" } ?? "App default") { draft.modelChoice = nil }
            ForEach(AgentProvider.allCases) { provider in
                Section(provider.title) {
                    ForEach(available.filter { $0.provider == provider }) { choice in
                        Button(choice.model + " · " + (choice.effort.isEmpty ? "default" : choice.effort)) { draft.modelChoice = choice }
                    }
                }
            }
        } label: {
            Label(draft.modelChoice.map { $0.model + " · " + ($0.effort.isEmpty ? "default" : $0.effort) } ?? model.view.defaultModelChoice.map { "Default model (\($0.shortLabel))" } ?? "Default model", systemImage: "cpu")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().foregroundStyle(theme.secondaryTextColor)
    }
    private var kind: Binding<GoalRepeat.Kind> {
        Binding(get: { draft.schedule.kind }, set: { kind in
            draft.schedule.kind = kind
            if kind == .weekly, draft.schedule.weekdays?.isEmpty != false { draft.schedule.weekdays = [GoalRepeat.isoWeekday(draft.schedule.start, .current)] }
            if kind == .interval, draft.schedule.everyMinutes == nil { draft.schedule.everyMinutes = 60 }
        })
    }
    private var start: Binding<Date> { Binding(get: { draft.schedule.start }, set: { draft.schedule.start = $0 }) }
}
