import ForemanLaunch
import ForemanStore
import SwiftUI

/// Confirms a bulk Execute: what starts, what queues, what's skipped and why.
struct BulkExecuteSheet: View {
    let model: AppModel
    let plan: BatchPlan
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let names = model.projectNames
        VStack(spacing: 0) {
            Form {
                if !plan.warnings.isEmpty {
                    Section {
                        ForEach(plan.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(Theme.warning)
                        }
                    }
                }
                if !plan.toStart.isEmpty {
                    Section("Will Start (\(plan.toStart.count))") {
                        ForEach(plan.toStart, id: \.key) { feature in
                            PlanRow(feature: feature, projectName: names[feature.projectId])
                        }
                    }
                }
                if !plan.toQueue.isEmpty {
                    Section {
                        ForEach(plan.toQueue, id: \.key) { feature in
                            PlanRow(feature: feature, projectName: names[feature.projectId])
                        }
                    } header: {
                        Text("Will Queue (\(plan.toQueue.count))")
                    } footer: {
                        Text("Queued features start as slots free up. The queue lives in the app and is lost if you quit.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if !plan.skipped.isEmpty {
                    Section("Skipped (\(plan.skipped.count))") {
                        ForEach(plan.skipped, id: \.feature.key) { skipped in
                            PlanRow(feature: skipped.feature, projectName: names[skipped.feature.projectId],
                                reason: skipped.reason.description)
                        }
                    }
                }
                if plan.isEmpty {
                    Text("Nothing to start.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            SheetButtons {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(startTitle) {
                    model.start(plan)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(plan.isEmpty)
            }
        }
        .frame(width: 520, height: 480)
    }

    private var startTitle: String {
        let total = plan.toStart.count + plan.toQueue.count
        return total == 1 ? "Start 1 Feature" : "Start \(total) Features"
    }
}

private struct PlanRow: View {
    let feature: Feature
    let projectName: String?
    var reason: String?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(feature.title)
                Text([projectName, reason].compactMap(\.self).joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            StatusPill(status: feature.status)
        }
    }
}
