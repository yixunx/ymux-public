import SwiftUI
import YmuxCore

/// Menu content can outlive the goal that built it (#335). Follow the live goal and
/// the same lead measurement the host will use at the next idle check.
struct FreshLeadMenuItems: View {
    @LiveModel var model: any WorkspaceHost
    let goalID: String
    private var goal: Goal? { model.view.goal(goalID) }
    private var threshold: Int { goal.map(model.view.freshLeadThreshold) ?? Goal.freshLeadDefaultThreshold }

    var body: some View {
        Toggle("Start a Fresh Lead When Idle", isOn: Binding(get: {
            goal.map(model.view.startsFreshLead) ?? false
        }, set: { GoalActions.setFreshLead(model, goalID, on: $0) }))

        let context = goal.flatMap(model.view.goalOwner)?.contextTokens.map { $0.formatted() } ?? "not measured"
        let label = "Threshold \(FreshLeadThresholdPicker.label(threshold)) · Context \(context)"
        if model.canSetGoalFreshLeadThreshold {
            Menu(label) {
                FreshLeadThresholdPicker(selection: Binding(get: { threshold }, set: {
                    GoalActions.setFreshLead(model, goalID, threshold: $0)
                })).pickerStyle(.inline).labelsHidden()
            }
        } else {
            Text(label)
            Text("Update host to edit threshold")
        }
    }
}

struct FreshLeadThresholdPicker: View {
    @Binding var selection: Int

    /// A tool can set any whole token count in the allowed range. Keep that value
    /// visible and selected, even when it is between presets.
    static func label(_ tokens: Int) -> String {
        tokens.isMultiple(of: 1_000) ? "\(tokens / 1_000)k" : tokens.formatted()
    }

    var body: some View {
        Picker("Fresh lead threshold", selection: $selection) {
            ForEach(Set([100_000, 150_000, 200_000, 300_000, selection]).sorted(), id: \.self) { tokens in
                Text(Self.label(tokens)).tag(tokens)
            }
        }
    }
}
