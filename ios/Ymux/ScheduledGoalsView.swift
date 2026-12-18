import SwiftUI
import YmuxProtocol

/// The Mac's Scheduled goals page on the phone (#266): each schedule with its times, project
/// and model, its last run (tap to open the goal it created), and Run Now, which creates
/// the goal right away without changing the schedule. Schedules are added and changed on
/// the Mac. Shown when the Mac lists `scheduledGoals` in `hello`. Its Triggers segment lists
/// what checks can wait on and the script triggers waiting for the user's approval.
struct ScheduledGoalsView: View {
    let model: AppModel
    @State private var path = NavigationPath()
    @State private var confirming: HostAPI.ScheduledGoal?
    @AppStorage("scheduledSegment") private var segment = "goals"

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if model.supports(.triggers) || segment == "triggers" {
                    Picker("Show", selection: $segment) {
                        Text("Scheduled goals").tag("goals")
                        Text((model.triggers?.pendingCount ?? 0) > 0 ? "Triggers (\(model.triggers!.pendingCount))" : "Triggers").tag("triggers")
                    }
                    .pickerStyle(.segmented).listRowBackground(Color.clear).listRowInsets(EdgeInsets()).accessibilityIdentifier("scheduledSegment")
                }
                if segment == "triggers" {
                    TriggersSection(model: model)
                } else if !model.supports(.scheduledGoals) {
                    Text(model.knowsFeatures ? "The ymux on your Mac is too old to show scheduled goals. Update it to see them here."
                                             : "Scheduled goals appear here once ymux on your Mac is reachable.")
                        .foregroundStyle(.secondary)
                } else if let items = model.scheduledGoals {
                    Section {
                        ForEach(items) { row($0) }
                    } footer: {
                        Text("A scheduled goal creates a new goal at the times you choose, as if you'd used New goal. Run Now creates one right away without changing the schedule. Add or change schedules in ymux on your Mac.")
                    }
                    if items.isEmpty { Text("No scheduled goals yet.").foregroundStyle(.secondary) }
                } else {
                    Text("Scheduled goals appear here once ymux on your Mac is reachable.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Scheduled")
            .navigationDestination(for: String.self) { GoalView(model: model, goalID: $0).toolbar(.hidden, for: .tabBar) }
            .navigationDestination(for: TriggerRoute.self) { route in
                TriggerApprovalView(model: model, route: route, openGoal: { path.append($0) }, done: { if !path.isEmpty { path.removeLast() } })
            }
            .refreshable { await model.refresh(); await model.loadTriggers() }
            .task { await model.loadScheduledGoals(); await model.loadTriggers() }
            .onChange(of: model.triggerRequest, initial: true) { _, request in
                guard let request else { return }
                model.triggerRequest = nil
                segment = "triggers"
                path = NavigationPath()
                path.append(TriggerRoute(id: request.id, version: request.version))
            }
            .toolbar { ToolbarItem(placement: .topBarLeading) { ConnectionButton(model: model) } }
            .confirmationDialog(confirming.map { "Create “\($0.title)” now?" } ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                                titleVisibility: .visible, presenting: confirming) { item in
                Button("Run Now") { Task { await model.runScheduledGoal(item.id) } }
            } message: { _ in Text("This creates the goal now. The schedule's next run doesn't change.") }
        }
        .opensGoals(model) { path.append($0) }
    }

    private func row(_ item: HostAPI.ScheduledGoal) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.title).font(.headline).lineLimit(2)
                Spacer(minLength: 6)
                if !item.enabled { Text("Off").font(.caption.bold()).foregroundStyle(.secondary) }
            }
            Text(item.summary + " · " + item.nextText(format: Self.format)).font(.subheadline).foregroundStyle(.secondary)
            Text((item.projectName ?? "Any project (the lead chooses)") + " · " + item.modelLabel + (item.background == true ? " · in the background" : "")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            if let last = item.lastRun { lastRun(item, last) }
            if let failure = item.lastError { Text(failure).font(.caption).foregroundStyle(.red) }
            runState(item)
            Button("Run Now") { confirming = item }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(model.connection != .connected || model.runState(item.id) == .sending)
                .accessibilityIdentifier("runNow-" + item.title)
                .padding(.top, 2)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func lastRun(_ item: HostAPI.ScheduledGoal, _ last: Date) -> some View {
        let goal = item.lastGoalID.flatMap { id in model.goals.first { $0.id == id } }
        HStack(spacing: 4) {
            Text("Last run " + Self.format(last) + (goal == nil ? "" : ":"))
            if let goal {
                Button(goal.title) { path.append(goal.id) }
                    .buttonStyle(.borderless).lineLimit(1)
                    .accessibilityIdentifier("lastRunGoal-" + item.title)
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private func runState(_ item: HostAPI.ScheduledGoal) -> some View {
        switch model.runState(item.id) {
        case .sending?: Label("Creating the goal…", systemImage: "clock").font(.caption).foregroundStyle(.secondary)
        case .failed(let message)?: Text("Couldn't run it: " + message).font(.caption).foregroundStyle(.red)
        case .created?, nil: EmptyView()
        }
    }

    /// As the Mac's page writes it ("Thu 12 Nov 09:00", like the schedule's own summary), in the phone's time zone.
    static func format(_ date: Date) -> String { formatter.string(from: date) }
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "EEE d MMM HH:mm"
        return formatter
    }()
}
