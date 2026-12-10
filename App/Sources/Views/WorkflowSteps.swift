import ForemanStore
import SwiftUI

/// Project Settings' list of workflow steps: stage, command and arguments, in the order sessions are told them.
struct ProjectStepsEditor: View {
    @Binding var steps: [WorkflowStep]

    var body: some View {
        // By position: a step's identity changes as it is typed.
        ForEach(Array(steps.indices), id: \.self) { index in
            HStack(spacing: 6) {
                StagePicker(stage: binding(index, \.stage, default: .beforeReview))
                StepFields(
                    command: binding(index, \.command, default: ""), args: binding(index, \.args, default: ""))
                Button("Move Up", systemImage: "chevron.up") { steps.swapAt(index, index - 1) }
                    .disabled(index == 0)
                Button("Move Down", systemImage: "chevron.down") { steps.swapAt(index, index + 1) }
                    .disabled(index >= steps.count - 1)
                Button("Delete Step", systemImage: "minus.circle") { steps.remove(at: index) }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
        Button("Add Step", systemImage: "plus") { steps.append(WorkflowStep(command: "")) }
    }

    /// A field of step `index`; a view still around after its step was deleted reads `fallback`.
    private func binding<Value>(
        _ index: Int, _ path: WritableKeyPath<WorkflowStep, Value>, default fallback: Value
    ) -> Binding<Value> {
        Binding(
            get: { steps.indices.contains(index) ? steps[index][keyPath: path] : fallback },
            set: { if steps.indices.contains(index) { steps[index][keyPath: path] = $0 } })
    }
}

/// A feature's workflow steps by stage, ticked as its session logs them, with this feature's skips and additions.
struct FeatureStepsSection: View {
    let model: AppModel
    let detail: FeatureDetail

    @State private var newStage = WorkflowStage.beforeReview
    @State private var newCommand = ""
    @State private var newArgs = ""

    private var overrides: StepOverrides { detail.feature.stepOverrides ?? StepOverrides() }
    private var projectSteps: [WorkflowStep] { detail.project.workflowSteps }

    var body: some View {
        Section {
            if detail.project.disableSlashCommands {
                Text("This project's sessions run with skills and commands disabled, so they get no steps.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(WorkflowStage.allCases, id: \.self) { stage in
                    let statuses = detail.workflow.filter { $0.step.stage == stage }
                    let skipped = projectSteps.filter { $0.stage == stage && overrides.skipped.contains($0.id) }
                    if !statuses.isEmpty || !skipped.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(stage.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(statuses, id: \.step.id) { status in
                                row(status.step, done: status.done)
                            }
                            ForEach(skipped) { step in
                                skippedRow(step)
                            }
                        }
                    }
                }
                HStack(spacing: 6) {
                    StagePicker(stage: $newStage)
                    StepFields(command: $newCommand, args: $newArgs)
                        .onSubmit(add)
                    Button("Add", action: add)
                        .disabled(WorkflowStep(command: newCommand).normalised == nil)
                }
            }
        } header: {
            HStack {
                Text("Workflow Steps")
                Spacer()
                if detail.contract.enforceSteps, !detail.workflow.isEmpty {
                    Text("Required before review")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func row(_ step: WorkflowStep, done: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Color.green : Color.secondary)
                .accessibilityLabel(done ? "Done" : "Not done")
            Text(step.label)
                .font(.body.monospaced())
                .textSelection(.enabled)
            if overrides.added.contains(where: { $0.id == step.id }) {
                Text("this feature")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            let isProjects = projectSteps.contains { $0.id == step.id }
            Button(isProjects ? "Skip" : "Remove") {
                change { $0.remove(step, projectSteps: projectSteps) }
            }
            .buttonStyle(.link)
            .font(.callout)
            .help(isProjects ? "Don't run this step for this feature" : "Remove this feature's step")
        }
    }

    private func skippedRow(_ step: WorkflowStep) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "minus.circle")
                .foregroundStyle(.secondary)
            Text(step.label)
                .font(.body.monospaced())
                .strikethrough()
                .foregroundStyle(.secondary)
            Text("skipped")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Restore") { change { $0.add(step, projectSteps: projectSteps) } }
                .buttonStyle(.link)
                .font(.callout)
        }
    }

    private func add() {
        let step = WorkflowStep(command: newCommand, args: newArgs, stage: newStage)
        guard step.normalised != nil else { return }
        change { $0.add(step, projectSteps: projectSteps) }
        newCommand = ""
        newArgs = ""
    }

    private func change(_ edit: (inout StepOverrides) -> Void) {
        var changed = overrides
        edit(&changed)
        model.updateFeature(id: detail.feature.key, FeatureChange(stepOverrides: changed))
    }
}

private struct StagePicker: View {
    @Binding var stage: WorkflowStage

    var body: some View {
        Picker("Stage", selection: $stage) {
            ForEach(WorkflowStage.allCases, id: \.self) { stage in
                Text(stage.title).tag(stage)
            }
        }
        .labelsHidden()
        .fixedSize()
    }
}

private struct StepFields: View {
    @Binding var command: String
    @Binding var args: String

    var body: some View {
        TextField("Command", text: $command, prompt: Text("/code-review"))
            .labelsHidden()
            .font(.body.monospaced())
        TextField("Arguments", text: $args, prompt: Text("arguments"))
            .labelsHidden()
            .font(.body.monospaced())
            .frame(maxWidth: 120)
    }
}
