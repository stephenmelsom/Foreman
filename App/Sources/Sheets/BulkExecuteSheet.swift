import ForemanLaunch
import ForemanStore
import SwiftUI

/// Confirms a bulk Execute: what starts, what queues, what's skipped and why.
struct BulkExecuteSheet: View {
    let model: AppModel
    let plan: BatchPlan
    @Environment(\.dismiss) private var dismiss

    /// The batch's overrides: they apply to every feature that doesn't set its own.
    @State private var batchModel = ""
    @State private var batchEffort: ClaudeEffort?
    @State private var batchSubagents: SubagentPolicy?

    private var batch: SessionSettings {
        SessionSettings(model: batchModel, effort: batchEffort, subagents: batchSubagents)
    }

    /// The model, effort and subagent policy the feature will run with, e.g. "opus · high effort · subagents off".
    private func settingsSummary(_ feature: Feature) -> String? {
        let layers = model.settingLayers(feature: feature, projectId: feature.projectId, batch: batch)
        let parts = [
            layers.model.resolved, layers.effort.resolved.map { "\($0.rawValue) effort" },
            SubagentPolicyText.short(layers.subagents.resolved),
        ].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The known subagent types of every project in the batch.
    private func batchAgentTypes() -> [String] {
        let ids = Set((plan.toStart + plan.toQueue).map(\.projectId))
        var seen = Set<String>()
        return ids.sorted().compactMap { model.project(id: $0) }
            .flatMap { model.knownAgentTypes(project: $0) }
            .filter { seen.insert($0.lowercased()).inserted }
    }

    var body: some View {
        let names = model.projectNames
        VStack(spacing: 0) {
            Form {
                if !plan.isEmpty {
                    Section {
                        LabeledContent("Model") {
                            ModelField(text: $batchModel, placeholder: "Each feature's own")
                        }
                        LabeledContent("Effort") {
                            EffortPicker(effort: $batchEffort, placeholder: "Each feature's own")
                        }
                        LabeledContent("Subagents") {
                            SubagentPolicyField(
                                policy: batchSubagents, placeholder: "Each feature's own", live: true,
                                knownTypes: batchAgentTypes
                            ) { batchSubagents = $0 }
                        }
                    } header: {
                        Text("For This Batch")
                    } footer: {
                        Text("Applies to every feature here that doesn't set its own, queued ones included.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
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
                            PlanRow(feature: feature, projectName: names[feature.projectId],
                                reason: settingsSummary(feature))
                        }
                    }
                }
                if !plan.toQueue.isEmpty {
                    Section {
                        ForEach(plan.toQueue, id: \.key) { feature in
                            PlanRow(feature: feature, projectName: names[feature.projectId],
                                reason: queueReason(feature))
                        }
                    } header: {
                        Text("Will Queue (\(plan.toQueue.count))")
                    } footer: {
                        Text(
                            plan.waitingOn.isEmpty
                                ? "Queued features start as slots free up. The queue lives in the app and is lost if you quit."
                                : "Queued features start as slots free up, and once every blocker they wait on is done. The queue lives in the app and is lost if you quit.")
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
                    model.start(plan, settings: batch)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(plan.isEmpty)
            }
        }
        .frame(width: 520, height: 560)
    }

    /// "waits on #3", then the batch settings, if any.
    private func queueReason(_ feature: Feature) -> String? {
        let waiting = plan.waitingOn[feature.key].map { "waits on \(BatchPlan.list($0))" }
        let parts = [waiting, settingsSummary(feature)].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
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
