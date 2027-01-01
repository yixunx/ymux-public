import SwiftUI
import YmuxProtocol

struct UsageLimitsView: View {
    let model: AppModel
    @State private var failure: String?

    var body: some View {
        List {
            if let failure { Text(failure).foregroundStyle(.orange) }
            if model.connection == .connected, let limits = model.usageLimits {
                ForEach(limits.providers) { provider in
                    Section {
                        ForEach(Array(provider.windows.enumerated()), id: \.offset) { i, window in
                            VStack(alignment: .leading, spacing: 6) {
                                if let group = window.group, i == 0 || group != provider.windows[i - 1].group {
                                    Text(group).font(.subheadline.weight(.medium))
                                }
                                HStack {
                                    Text(window.label)
                                    Spacer()
                                    Text("\(window.remainingPercent)% left").monospacedDigit()
                                }
                                ProgressView(value: Double(window.remainingPercent), total: 100)
                                    .tint(window.remainingPercent <= 10 ? .orange : .accentColor)
                                if let reset = window.resetsAt {
                                    Text("Resets \(reset.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if let error = provider.error {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                    } header: {
                        HStack {
                            Text(provider.name)
                            Spacer()
                            if provider.refreshing { ProgressView().controlSize(.small) }
                            else if let date = provider.updatedAt {
                                Text("\(provider.error == nil ? "Updated" : "Stale") \(date, style: .relative) ago")
                            }
                        }.textCase(nil)
                    }
                }
            }
        }
        .navigationTitle("Usage limits")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh") {
                    failure = nil
                    Task {
                        do { try await model.refreshUsageLimits() }
                        catch { failure = error.localizedDescription }
                    }
                }.disabled(model.usageLimits?.refreshing != false)
                .accessibilityIdentifier("usage-refresh")
            }
        }
    }
}
